import UIKit
import Photos

enum DeveloperSupport {
    static let email = "luojuly517@qq.com"
    static let alipay = URL(string: "https://qr.alipay.com/fkx16608y1puemmltuocze0")!

    static func niuNamesView() -> UIStackView {
        let groups = Dictionary(grouping: SupporterDirectory.niuSupporters, by: \.tier)
        return namesView(groups.keys.sorted(by: >).map { (tier: $0, people: groups[$0, default: []]) })
    }

    static func groups(in directory: SupporterDirectory?) -> [(tier: Int, people: [SupporterDirectory.Supporter])] {
        guard let directory else { return [] }
        return (1...6).reversed().compactMap { tier in
            let people = directory.supporters.filter { directory.displayTier(for: $0) == tier }
            return people.isEmpty ? nil : (tier, people)
        }
    }

    static func namesView(_ groups: [(tier: Int, people: [SupporterDirectory.Supporter])]) -> UIStackView {
        let stack = UIStackView()
        stack.axis = .vertical
        stack.spacing = 14
        for group in groups {
            let ember = group.tier == 6
            let label = ember ? EmberSupporterLabel() : UILabel()
            label.font = .preferredFont(forTextStyle: ember ? .headline : .body)
            label.adjustsFontForContentSizeCategory = true
            label.textColor = color(for: group.tier)
            label.numberOfLines = 0
            label.lineBreakMode = .byWordWrapping
            // WORD JOINER keeps a nickname together; spaces between names are the wrap opportunities.
            let names = group.people.map { $0.name.map(String.init).joined(separator: "\u{2060}") }
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = 8
            var attributes: [NSAttributedString.Key: Any] = [
                .font: UIFont.preferredFont(forTextStyle: ember ? .headline : .body),
                .foregroundColor: color(for: group.tier),
                .paragraphStyle: paragraph
            ]
            if ember {
                attributes[.strokeColor] = UIColor(red: 1, green: 0.65, blue: 0.23, alpha: 1)
                attributes[.strokeWidth] = -3
            }
            label.attributedText = NSAttributedString(string: names.joined(separator: "    "), attributes: attributes)
            label.accessibilityLabel = group.people.map(\.name).joined(separator: CWL("，"))
            stack.addArrangedSubview(label)
        }
        return stack
    }

    static func contact(from controller: UIViewController) {
        let sheet = UIAlertController(title: CWL("联系作者"), message: email, preferredStyle: .actionSheet)
        sheet.addAction(UIAlertAction(title: CWL("发送邮件"), style: .default) { _ in
            composeEmail(from: controller)
        })
        sheet.addAction(UIAlertAction(title: CWL("复制邮箱"), style: .default) { _ in
            UIPasteboard.general.string = email
            let notice = UIAlertController(title: CWL("已复制邮箱"), message: email, preferredStyle: .alert)
            notice.addAction(UIAlertAction(title: CWL("好"), style: .default))
            controller.present(notice, animated: true)
        })
        sheet.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
        sheet.popoverPresentationController?.sourceView = controller.view
        sheet.popoverPresentationController?.sourceRect = CGRect(x: controller.view.bounds.midX, y: controller.view.bounds.maxY - 80, width: 1, height: 1)
        controller.present(sheet, animated: true)
    }

    static func composeEmail(from controller: UIViewController, subject: String = CWL("CarWithin 小牛版反馈")) {
        var url = URLComponents()
        url.scheme = "mailto"; url.path = email
        url.queryItems = [URLQueryItem(name: "subject", value: subject)]
        guard let address = url.url else { return }
        UIApplication.shared.open(address) { opened in
            guard !opened else { return }
            DispatchQueue.main.async { contact(from: controller) }
        }
    }

    static func color(for tier: Int) -> UIColor {
        switch tier {
        case 6: return UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 1, green: 0.35, blue: 0.23, alpha: 1) : UIColor(red: 0.67, green: 0.13, blue: 0.08, alpha: 1) }
        case 5: return UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.94, green: 0.76, blue: 0.36, alpha: 1) : UIColor(red: 0.48, green: 0.32, blue: 0.04, alpha: 1) }
        case 4: return UIColor { $0.userInterfaceStyle == .dark ? .systemPurple : UIColor(red: 0.49, green: 0.23, blue: 0.68, alpha: 1) }
        case 3: return .systemBlue
        case 2: return UIColor { $0.userInterfaceStyle == .dark ? .systemGreen : UIColor(red: 0.12, green: 0.43, blue: 0.23, alpha: 1) }
        default: return .label
        }
    }
}

private final class EmberSupporterLabel: UILabel {
    private let highlight = CAGradientLayer()
    private let textMask = UILabel()

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let attributedText, !attributedText.string.isEmpty else { return }
        let maskText = NSMutableAttributedString(attributedString: attributedText)
        let range = NSRange(location: 0, length: maskText.length)
        maskText.removeAttribute(.strokeWidth, range: range)
        maskText.addAttribute(.foregroundColor, value: UIColor.white, range: range)
        textMask.attributedText = maskText
        textMask.numberOfLines = numberOfLines
        textMask.lineBreakMode = lineBreakMode
        textMask.frame = bounds
        highlight.frame = bounds
        if highlight.superlayer == nil {
            highlight.mask = textMask.layer
            layer.addSublayer(highlight)
        }
        let dark = traitCollection.userInterfaceStyle == .dark
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        highlight.startPoint = CGPoint(x: 0, y: 0.25)
        highlight.endPoint = CGPoint(x: 1, y: 0.75)
        highlight.locations = [0, 0.22, 0.53, 0.78, 1]
        highlight.colors = [
            UIColor(red: 0.82, green: 0.14, blue: 0.10, alpha: 1).cgColor,
            UIColor(red: 1, green: dark ? 0.62 : 0.37, blue: 0.10, alpha: 1).cgColor,
            UIColor(red: 0.91, green: 0.24, blue: 0.11, alpha: 1).cgColor,
            UIColor(red: 1, green: dark ? 0.52 : 0.32, blue: 0.08, alpha: 1).cgColor,
            DeveloperSupport.color(for: 6).resolvedColor(with: traitCollection).cgColor
        ]
        layer.shadowColor = UIColor(red: 1, green: 0.32, blue: 0.08, alpha: 1).cgColor
        layer.shadowOffset = .zero
        CATransaction.commit()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        NotificationCenter.default.removeObserver(self, name: UIAccessibility.reduceMotionStatusDidChangeNotification, object: nil)
        if window != nil {
            NotificationCenter.default.addObserver(self, selector: #selector(updateGlow), name: UIAccessibility.reduceMotionStatusDidChangeNotification, object: nil)
        }
        updateGlow()
    }

    @objc private func updateGlow() {
        layer.removeAnimation(forKey: "supporterGlow")
        layer.shadowOpacity = 0.34
        layer.shadowRadius = 4
        guard window != nil, !UIAccessibility.isReduceMotionEnabled else { return }
        let duration: CFTimeInterval = 2.8
        let opacity = CABasicAnimation(keyPath: "shadowOpacity")
        opacity.duration = duration
        opacity.fromValue = 0.25
        opacity.toValue = 0.70
        let radius = CABasicAnimation(keyPath: "shadowRadius")
        radius.duration = duration
        radius.fromValue = 3
        radius.toValue = 6
        let pulse = CAAnimationGroup()
        pulse.animations = [opacity, radius]
        pulse.duration = duration
        pulse.autoreverses = true
        pulse.repeatCount = .infinity
        pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(pulse, forKey: "supporterGlow")
    }
}

final class ContributionsViewController: UITableViewController {
    private let store = SupporterDirectoryStore()
    private var refreshTask: Task<Void, Never>?
    private var groups: [(tier: Int, people: [SupporterDirectory.Supporter])] = []
    private var directory: SupporterDirectory? { store.directory }

    init() { super.init(style: .insetGrouped); title = CWL("赞赏与支持") }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    deinit { refreshTask?.cancel() }

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.largeTitleDisplayMode = .never
        navigationItem.rightBarButtonItem = UIBarButtonItem(image: UIImage(systemName: "info.circle"), style: .plain,
                                                           target: self, action: #selector(showInformation))
        navigationItem.rightBarButtonItem?.accessibilityLabel = CWL("名单说明")
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 56
        tableView.cellLayoutMarginsFollowReadableWidth = true
        refreshControl = UIRefreshControl()
        refreshControl?.addTarget(self, action: #selector(refreshDirectory), for: .valueChanged)
        rebuild()
        refreshDirectory()
    }

    private func rebuild() {
        groups = DeveloperSupport.groups(in: directory)
        tableView.reloadData()
    }

    @objc private func refreshDirectory() {
        guard refreshTask == nil else { refreshControl?.endRefreshing(); return }
        refreshTask = Task { [weak self] in
            guard let self else { return }
            if await store.refresh() { rebuild() }
            refreshControl?.endRefreshing()
            refreshTask = nil
        }
    }
    @objc private func showInformation() { navigationController?.pushViewController(SupportInformationViewController(), animated: true) }

    private enum Section: Int, CaseIterable {
        case intro, niu, original, niuSupporters, supporters, contact
    }

    private func contributors(in section: Section?) -> [SupporterDirectory.Contributor]? {
        switch section {
        case .niu: return SupporterDirectory.niuContributors
        case .original: return directory?.appContributors ?? []
        default: return nil
        }
    }

    override func numberOfSections(in tableView: UITableView) -> Int { Section.allCases.count }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        max(1, contributors(in: Section(rawValue: section))?.count ?? 0)
    }
    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        switch Section(rawValue: section) {
        case .niu: return CWL("小牛版开发与测试贡献")
        case .original: return CWL("Carwithin 原版开发与测试贡献")
        case .niuSupporters: return CWL("小牛版赞赏名单")
        case .supporters: return CWL("CarWithin 原作者 赞赏名单")
        default: return nil
        }
    }
    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        if Section(rawValue: section) == .supporters { return CWL("作者旗下多个项目共用这份赞赏名单，感谢大家对开发与维护的支持。") }
        if Section(rawValue: section) == .contact {
            return CWL("原作者名单更新于 {1}。昵称有误、漏登或需要匿名、移除，可通过邮箱联系作者。", [directory?.updatedAt ?? "—"])
        }
        return nil
    }

    private func namesCell(_ names: UIView) -> UITableViewCell {
        let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
        cell.selectionStyle = .none
        names.translatesAutoresizingMaskIntoConstraints = false
        cell.contentView.addSubview(names)
        let margins = cell.contentView.layoutMarginsGuide
        NSLayoutConstraint.activate([
            names.leadingAnchor.constraint(equalTo: margins.leadingAnchor),
            names.trailingAnchor.constraint(equalTo: margins.trailingAnchor),
            names.topAnchor.constraint(equalTo: margins.topAnchor, constant: 8),
            names.bottomAnchor.constraint(equalTo: margins.bottomAnchor, constant: -8)
        ])
        return cell
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if previousTraitCollection?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory ||
            previousTraitCollection?.userInterfaceStyle != traitCollection.userInterfaceStyle {
            tableView.reloadData()
        }
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let section = Section(rawValue: indexPath.section)
        if section == .niuSupporters { return namesCell(DeveloperSupport.niuNamesView()) }
        if section == .supporters { return namesCell(DeveloperSupport.namesView(groups)) }
        let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
        cell.selectionStyle = .none
        var content = cell.defaultContentConfiguration()
        content.textProperties.numberOfLines = 0
        content.secondaryTextProperties.numberOfLines = 0
        if section == .intro {
            content.image = UIImage(systemName: "heart.circle.fill")
            content.imageProperties.tintColor = .systemOrange
            content.text = CWL("感谢每一位同行者")
            content.textProperties.font = .preferredFont(forTextStyle: .headline)
            content.secondaryText = CWL("一起让更多车型用上 CarPlay。感谢大家的代码、适配测试、资料与赞赏支持。")
        } else if let people = contributors(in: section) {
            if people.isEmpty {
                content.text = CWL("致谢名单持续整理中")
                content.secondaryText = CWL("感谢帮助优化代码、适配车型、实车测试和提供资料的朋友。")
                content.textProperties.color = .secondaryLabel
            } else {
                let person = people[indexPath.row]
                if person.github != nil { cell.accessoryType = .disclosureIndicator; cell.selectionStyle = .default }
                let prefersLargerText = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
                if prefersLargerText {
                    content.text = person.name
                    content.secondaryText = person.contribution
                } else {
                    let font = UIFont.preferredFont(forTextStyle: .subheadline)
                    let line = NSMutableAttributedString(string: person.name,
                        attributes: [.font: UIFont.systemFont(ofSize: font.pointSize, weight: .semibold), .foregroundColor: UIColor.label])
                    line.append(NSAttributedString(string: " · " + person.contribution,
                        attributes: [.font: font, .foregroundColor: UIColor.secondaryLabel]))
                    if section == .original {
                        content.textProperties.numberOfLines = 1
                        content.textProperties.lineBreakMode = .byTruncatingTail
                    } else {
                        content.textProperties.lineBreakMode = .byWordWrapping
                    }
                    content.attributedText = line
                }
                cell.accessibilityLabel = person.name + CWL("，") + person.contribution
                if person.github != nil { cell.accessibilityTraits.insert(.link) }
            }
        } else {
            content.text = CWL("联系作者")
            content.secondaryText = DeveloperSupport.email
            content.image = UIImage(systemName: "envelope")
            content.imageProperties.tintColor = .systemBlue
            cell.accessoryType = .disclosureIndicator; cell.selectionStyle = .default
        }
        cell.contentConfiguration = content
        return cell
    }
    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        let section = Section(rawValue: indexPath.section)
        if let people = contributors(in: section),
           people.indices.contains(indexPath.row), let login = people[indexPath.row].github,
           login.range(of: "^[A-Za-z0-9-]+$", options: .regularExpression) != nil,
           let url = URL(string: "https://github.com/\(login)") { UIApplication.shared.open(url) }
        if section == .contact { DeveloperSupport.contact(from: self) }
    }
}

final class SupportInformationViewController: UITableViewController {
    private let rules: [(String, String, String, UIColor)] = [
        (CWL("展示昵称"), CWL("优先使用备注昵称。未备注时，微信使用赞赏昵称，支付宝使用脱敏姓名。"), "person.text.rectangle", .systemBlue),
        (CWL("匿名或不上名单"), CWL("备注「匿名」隐藏昵称；备注「不上名单」不展示。也可通过邮件修改或移除。"), "hand.raised.fill", .systemTeal),
        (CWL("累计与颜色"), CWL("小牛版仅展示昵称。原作者名单按累计赞赏金额区分颜色，不展示具体金额。"), "paintpalette.fill", .systemPurple)
    ]
    init() { super.init(style: .insetGrouped); title = CWL("名单说明") }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.largeTitleDisplayMode = .never
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 100
    }
    override func numberOfSections(in tableView: UITableView) -> Int { 3 }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { section == 1 ? rules.count : 1 }
    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        section == 1 ? CWL("昵称与展示") : section == 2 ? CWL("修改、补登与核对") : nil
    }
    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        if section == 1 { return CWL("赞赏自愿，不影响软件使用或适配安排。") }
        if section == 2 { return CWL("名单定期整理；离线设备可能稍后同步。") }
        return nil
    }
    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
        cell.selectionStyle = .none
        if indexPath.section == 2 {
            let note = UILabel()
            note.text = CWL("请说明昵称、支持的作者和需要修改的内容。涉及原作者名单时，由小牛版作者协助核对。请勿发送完整订单号或未遮挡的支付截图。")
            note.font = .preferredFont(forTextStyle: .subheadline); note.textColor = .secondaryLabel
            note.numberOfLines = 0; note.adjustsFontForContentSizeCategory = true
            let address = UILabel(); address.text = DeveloperSupport.email
            address.font = .preferredFont(forTextStyle: .headline); address.adjustsFontForContentSizeCategory = true
            address.textColor = .label
            var sendConfig = UIButton.Configuration.tinted()
            sendConfig.title = CWL("发送邮件"); sendConfig.image = UIImage(systemName: "envelope")
            sendConfig.imagePadding = 6; sendConfig.cornerStyle = .capsule
            let send = UIButton(configuration: sendConfig, primaryAction: UIAction { [weak self] _ in
                guard let self else { return }
                DeveloperSupport.composeEmail(from: self, subject: CWL("赞赏名单修改或核对"))
            })
            var copyConfig = UIButton.Configuration.gray()
            copyConfig.title = CWL("复制邮箱"); copyConfig.image = UIImage(systemName: "doc.on.doc")
            copyConfig.imagePadding = 6; copyConfig.cornerStyle = .capsule
            let copy = UIButton(configuration: copyConfig, primaryAction: UIAction { [weak self] _ in
                UIPasteboard.general.string = DeveloperSupport.email
                let alert = UIAlertController(title: CWL("已复制邮箱"), message: DeveloperSupport.email, preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: CWL("好"), style: .default)); self?.present(alert, animated: true)
            })
            let buttons = UIStackView(arrangedSubviews: [send, copy])
            buttons.axis = .horizontal; buttons.spacing = 10; buttons.distribution = .fillEqually
            send.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
            let stack = UIStackView(arrangedSubviews: [address, note, buttons])
            stack.axis = .vertical; stack.spacing = 14; stack.translatesAutoresizingMaskIntoConstraints = false
            cell.contentView.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(equalTo: cell.contentView.layoutMarginsGuide.leadingAnchor),
                stack.trailingAnchor.constraint(equalTo: cell.contentView.layoutMarginsGuide.trailingAnchor),
                stack.topAnchor.constraint(equalTo: cell.contentView.topAnchor, constant: 18),
                stack.bottomAnchor.constraint(equalTo: cell.contentView.bottomAnchor, constant: -18)
            ])
            return cell
        }
        var content = cell.defaultContentConfiguration()
        content.textProperties.font = .preferredFont(forTextStyle: .headline)
        content.textProperties.numberOfLines = 0
        content.secondaryTextProperties.font = .preferredFont(forTextStyle: .subheadline)
        content.secondaryTextProperties.color = .secondaryLabel
        content.secondaryTextProperties.numberOfLines = 0
        content.textToSecondaryTextVerticalPadding = 6
        content.directionalLayoutMargins.top = 16; content.directionalLayoutMargins.bottom = 16
        if indexPath.section == 0 {
            content.text = CWL("每一份支持，都值得感谢")
            content.secondaryText = CWL("小牛版和 CarWithin 原作者的赞赏名单分别展示，感谢每一份支持。")
            content.image = SettingsIcon.image("heart.fill", .systemOrange)
        } else {
            let rule = rules[indexPath.row]
            content.text = rule.0; content.secondaryText = rule.1
            content.image = SettingsIcon.image(rule.2, rule.3)
        }
        cell.contentConfiguration = content
        return cell
    }
}

/// A QR code plus its recipient, so preview, labels and saving stay in sync.
private struct SupportQRCode {
    let recipient: String
    let method: String
    let imageName: String
    let alipayURL: URL?
    /// QR-only image. The two LuoJuly posters are cropped to their measured QR square;
    /// any other source keeps its original image.
    var image: UIImage? {
        guard let source = UIImage(named: imageName) else { return nil }
        let measured: (size: CGSize, rect: CGRect)
        switch imageName {
        case "luojuly-weixin":
            measured = (CGSize(width: 828, height: 1124), CGRect(x: 202, y: 256, width: 424, height: 424))
        case "luojuly-alipay":
            measured = (CGSize(width: 853, height: 1280), CGRect(x: 200, y: 345, width: 452, height: 452))
        default:
            return source
        }
        guard let cgImage = source.cgImage else { return source }
        let pixels = CGSize(width: CGFloat(cgImage.width), height: CGFloat(cgImage.height))
        let scaleX = pixels.width / measured.size.width
        let scaleY = pixels.height / measured.size.height
        let rect = CGRect(x: (measured.rect.minX * scaleX).rounded(.down),
                          y: (measured.rect.minY * scaleY).rounded(.down),
                          width: (measured.rect.width * scaleX).rounded(.down),
                          height: (measured.rect.height * scaleY).rounded(.down))
            .intersection(CGRect(origin: .zero, size: pixels))
        guard rect.width >= 1, rect.height >= 1, let cropped = cgImage.cropping(to: rect) else { return source }
        return UIImage(cgImage: cropped, scale: source.scale, orientation: source.imageOrientation)
    }
}

/// Saves one QR image to the photo library after asking for add-only permission.
private enum SupportPhotoSaver {
    static func save(_ image: UIImage, recipient: String, from controller: UIViewController, completion: (() -> Void)? = nil) {
        Task { @MainActor in
            defer { completion?() }
            let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard status == .authorized || status == .limited else {
                let prompt = UIAlertController(title: CWL("需要保存照片的权限"),
                    message: CWL("请在系统设置中允许 CarWithin 添加照片，然后重试。"), preferredStyle: .alert)
                prompt.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
                prompt.addAction(UIAlertAction(title: CWL("打开设置"), style: .default) { _ in
                    if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                })
                controller.present(prompt, animated: true)
                return
            }
            do {
                try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest.creationRequestForAsset(from: image) }
                let notice = UIAlertController(title: CWL("已保存到相册"),
                    message: CWL("已保存 {1} 的收款码，可在支付应用中从相册选择。", [recipient]), preferredStyle: .alert)
                notice.addAction(UIAlertAction(title: CWL("好"), style: .default))
                controller.present(notice, animated: true)
            } catch {
                let notice = UIAlertController(title: CWL("保存失败"),
                    message: CWL("请稍后重试，或检查相册权限及可用存储空间。"), preferredStyle: .alert)
                notice.addAction(UIAlertAction(title: CWL("好"), style: .default))
                controller.present(notice, animated: true)
            }
        }
    }
}

/// Large preview for one QR code with the matching recipient name.
private final class SupportQRPreviewViewController: UIViewController {
    private let code: SupportQRCode
    private let scrollView = UIScrollView()
    private let contentStack = UIStackView()
    private let imageView = UIImageView()
    private let saveButton = UIButton(type: .system)
    private var saving = false

    init(code: SupportQRCode) {
        self.code = code
        super.init(nibName: nil, bundle: nil)
        title = "\(code.method) · \(code.recipient)"
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemGroupedBackground
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: CWL("完成"), style: .done,
            target: self, action: #selector(close))

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scrollView)
        contentStack.axis = .vertical
        contentStack.alignment = .center
        contentStack.spacing = 12
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(contentStack)
        let contentWidth = contentStack.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor, constant: -40)
        contentWidth.priority = .defaultHigh
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            contentStack.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor, constant: 20),
            contentStack.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor, constant: -20),
            contentStack.centerXAnchor.constraint(equalTo: scrollView.frameLayoutGuide.centerXAnchor),
            contentStack.widthAnchor.constraint(lessThanOrEqualToConstant: 480),
            contentWidth
        ])

        imageView.image = code.image
        imageView.contentMode = .scaleAspectFit
        imageView.backgroundColor = .white
        imageView.layer.cornerRadius = 12
        imageView.clipsToBounds = true
        imageView.translatesAutoresizingMaskIntoConstraints = false
        imageView.isAccessibilityElement = true
        imageView.accessibilityLabel = "\(code.recipient) \(code.method)"
        imageView.widthAnchor.constraint(equalTo: contentStack.widthAnchor).isActive = true
        imageView.heightAnchor.constraint(equalTo: imageView.widthAnchor, multiplier: 1.25).isActive = true

        let caption = UILabel()
        caption.text = CWL("收款方")
        caption.font = .preferredFont(forTextStyle: .caption1)
        caption.textColor = .secondaryLabel
        caption.adjustsFontForContentSizeCategory = true
        caption.widthAnchor.constraint(equalTo: contentStack.widthAnchor).isActive = true

        let name = UILabel()
        name.text = code.recipient
        name.font = .preferredFont(forTextStyle: .title3)
        name.textAlignment = .center
        name.numberOfLines = 0
        name.adjustsFontForContentSizeCategory = true
        name.widthAnchor.constraint(equalTo: contentStack.widthAnchor).isActive = true

        var configuration = UIButton.Configuration.tinted()
        configuration.title = CWL("保存到相册")
        configuration.image = UIImage(systemName: "arrow.down.to.line")
        configuration.imagePadding = 6
        configuration.cornerStyle = .capsule
        configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var result = incoming; result.font = UIFont.preferredFont(forTextStyle: .subheadline); return result
        }
        saveButton.configuration = configuration
        saveButton.addTarget(self, action: #selector(save), for: .touchUpInside)
        saveButton.widthAnchor.constraint(equalTo: contentStack.widthAnchor).isActive = true
        saveButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true

        let hint = UILabel()
        hint.text = CWL("保存后可在微信「扫一扫」中从相册选择这张收款码。")
        hint.font = .preferredFont(forTextStyle: .footnote)
        hint.textColor = .secondaryLabel
        hint.textAlignment = .center
        hint.numberOfLines = 0
        hint.adjustsFontForContentSizeCategory = true
        hint.widthAnchor.constraint(equalTo: contentStack.widthAnchor).isActive = true

        contentStack.addArrangedSubview(imageView)
        contentStack.addArrangedSubview(caption)
        contentStack.addArrangedSubview(name)
        contentStack.addArrangedSubview(saveButton)
        contentStack.addArrangedSubview(hint)
    }

    @objc private func save() {
        guard !saving, let image = code.image else { return }
        saving = true
        saveButton.isEnabled = false
        SupportPhotoSaver.save(image, recipient: code.recipient, from: self) { [weak self] in
            self?.saving = false
            self?.saveButton.isEnabled = true
        }
    }

    @objc private func close() { dismiss(animated: true) }
}

/// Offline payment cards and the same compact list used by the About page.
final class DeveloperSupportViewController: UITableViewController {
    private var savingQRCode = false
    private let openAlipayOnEntry: Bool
    private let store = SupporterDirectoryStore()
    private var refreshTask: Task<Void, Never>?

    init(openAlipayOnEntry: Bool = true) {
        self.openAlipayOnEntry = openAlipayOnEntry
        super.init(style: .insetGrouped)
        title = CWL("请我喝杯咖啡")
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    deinit { refreshTask?.cancel() }
    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.largeTitleDisplayMode = .never
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 180
        navigationItem.rightBarButtonItem = UIBarButtonItem(image: UIImage(systemName: "info.circle"), style: .plain,
            target: self, action: #selector(showInformation))
        navigationItem.rightBarButtonItem?.accessibilityLabel = CWL("名单说明")
        refreshTask = Task { [weak self] in
            guard let self else { return }
            if await store.refresh() { tableView.reloadData() }
            refreshTask = nil
        }
    }
    @objc private func showInformation() { navigationController?.pushViewController(SupportInformationViewController(), animated: true) }
    override func numberOfSections(in tableView: UITableView) -> Int { 5 }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { 1 }
    private func sectionTitle(_ section: Int) -> String? {
        switch section {
        case 1: return CWL("小牛版作者 LuoJuly")
        case 2: return CWL("CarWithin 原作者")
        case 3: return CWL("小牛版赞赏名单")
        case 4: return CWL("CarWithin 原作者 赞赏名单")
        default: return nil
        }
    }
    override func tableView(_ tableView: UITableView, viewForHeaderInSection section: Int) -> UIView? {
        guard let title = sectionTitle(section) else { return nil }
        let header = UITableViewHeaderFooterView(reuseIdentifier: nil)
        var content = UIListContentConfiguration.groupedHeader()
        content.text = title
        header.contentConfiguration = content
        return header
    }
    override func tableView(_ tableView: UITableView, heightForHeaderInSection section: Int) -> CGFloat {
        sectionTitle(section) == nil ? .leastNormalMagnitude : UITableView.automaticDimension
    }
    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        switch section {
        case 2: return CWL("轻点收款码可查看大图，长按可保存；保存后可在微信「扫一扫」中从相册选择。")
        case 4: return CWL("这份赞赏名单属于 CarWithin 原作者，感谢大家对原作者的支持。")
        default: return nil
        }
    }
    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if previousTraitCollection?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory ||
            previousTraitCollection?.userInterfaceStyle != traitCollection.userInterfaceStyle { tableView.reloadData() }
    }
    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
        cell.selectionStyle = .none
        if indexPath.section == 0 {
            var content = cell.defaultContentConfiguration()
            content.text = CWL("感谢你对开发与维护的支持")
            content.textProperties.font = .preferredFont(forTextStyle: .headline)
            content.textProperties.numberOfLines = 0
            content.secondaryText = CWL("赞赏完全自愿，不影响功能使用。付款前请核对收款方。")
            content.secondaryTextProperties.numberOfLines = 0
            cell.contentConfiguration = content
            return cell
        }
        let custom: UIView
        switch indexPath.section {
        case 1:
            let cards = UIStackView(arrangedSubviews: [paymentCard(wechat: true, role: .niuMaintainer),
                                                       paymentCard(wechat: false, role: .niuMaintainer)])
            cards.axis = .horizontal; cards.spacing = 12; cards.distribution = .fillEqually
            custom = cards
            cell.backgroundColor = .clear
        case 2:
            let cards = UIStackView(arrangedSubviews: [paymentCard(wechat: true, role: .upstreamAuthor),
                                                       paymentCard(wechat: false, role: .upstreamAuthor)])
            cards.axis = .horizontal; cards.spacing = 12; cards.distribution = .fillEqually
            custom = cards
            cell.backgroundColor = .clear
        case 3:
            custom = DeveloperSupport.niuNamesView()
        default:
            custom = DeveloperSupport.namesView(DeveloperSupport.groups(in: store.directory))
        }
        custom.translatesAutoresizingMaskIntoConstraints = false
        cell.contentView.addSubview(custom)
        let inset: CGFloat = (indexPath.section == 1 || indexPath.section == 2) ? 0 : 20
        NSLayoutConstraint.activate([
            custom.leadingAnchor.constraint(equalTo: cell.contentView.leadingAnchor, constant: inset),
            custom.trailingAnchor.constraint(equalTo: cell.contentView.trailingAnchor, constant: -inset),
            custom.topAnchor.constraint(equalTo: cell.contentView.topAnchor, constant: inset),
            custom.bottomAnchor.constraint(equalTo: cell.contentView.bottomAnchor, constant: -inset)
        ])
        return cell
    }

    private enum SupportRole { case niuMaintainer, upstreamAuthor }

    private var maintainerCodes: [SupportQRCode] {
        [
            SupportQRCode(recipient: "七月(**奇)", method: CWL("微信"), imageName: "luojuly-weixin", alipayURL: nil),
            SupportQRCode(recipient: "3D打印小世界", method: CWL("支付宝"), imageName: "luojuly-alipay",
                          alipayURL: URL(string: "https://qr.alipay.com/2m610324rhm8pk2xfrsbmee"))
        ]
    }
    private var upstreamCodes: [SupportQRCode] {
        [
            SupportQRCode(recipient: CWL("CarWithin 原作者"), method: CWL("微信"), imageName: "support-wechat.png", alipayURL: nil),
            SupportQRCode(recipient: CWL("CarWithin 原作者"), method: CWL("支付宝"), imageName: "support-alipay.png",
                          alipayURL: DeveloperSupport.alipay)
        ]
    }
    private var allCodes: [SupportQRCode] { maintainerCodes + upstreamCodes }

    private func paymentCard(wechat: Bool, role: SupportRole) -> UIView {
        let index = (role == .niuMaintainer ? 0 : 2) + (wechat ? 0 : 1)
        let code = allCodes[index]
        let card = UIView()
        card.backgroundColor = .secondarySystemGroupedBackground
        card.layer.cornerRadius = 20; card.layer.cornerCurve = .continuous
        let color: UIColor = wechat ? .systemGreen : .systemBlue
        let title = UILabel()
        title.text = (role == .upstreamAuthor && wechat) ? CWL("微信赞赏") : code.method
        title.font = .preferredFont(forTextStyle: .headline); title.adjustsFontForContentSizeCategory = true
        title.textAlignment = .center; title.numberOfLines = 0
        let image = UIImageView(image: code.image)
        image.contentMode = .scaleAspectFit; image.backgroundColor = .white
        image.layer.cornerRadius = 12; image.clipsToBounds = true
        image.translatesAutoresizingMaskIntoConstraints = false
        image.heightAnchor.constraint(equalTo: image.widthAnchor).isActive = true
        image.isAccessibilityElement = true
        image.accessibilityLabel = "\(code.recipient) \(code.method)"
        image.accessibilityTraits.insert(.button)
        image.accessibilityHint = CWL("轻点查看大图，长按保存到相册")
        image.isUserInteractionEnabled = true
        image.tag = index
        let hold = UILongPressGestureRecognizer(target: self, action: #selector(heldQRCode(_:)))
        let tap = UITapGestureRecognizer(target: self, action: #selector(tappedQRCode(_:)))
        tap.require(toFail: hold)
        image.addGestureRecognizer(hold)
        image.addGestureRecognizer(tap)
        let recipient = UILabel()
        recipient.text = code.recipient
        recipient.font = .preferredFont(forTextStyle: .subheadline)
        recipient.textColor = .secondaryLabel
        recipient.adjustsFontForContentSizeCategory = true
        recipient.textAlignment = .center; recipient.numberOfLines = 0
        let showsOriginalWeChat = role == .upstreamAuthor && wechat
        var configuration = UIButton.Configuration.tinted()
        configuration.title = wechat
            ? (showsOriginalWeChat ? CWL("保存赞赏码") : CWL("保存收款码"))
            : CWL("打开支付宝")
        configuration.image = UIImage(systemName: wechat
            ? "arrow.down.to.line"
            : "arrow.up.right")
        configuration.imagePadding = 5
        configuration.baseForegroundColor = color
        configuration.baseBackgroundColor = color
        configuration.cornerStyle = .capsule
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 8, leading: 6, bottom: 8, trailing: 6)
        configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var result = incoming; result.font = UIFont.preferredFont(forTextStyle: .subheadline); return result
        }
        let button = UIButton(configuration: configuration, primaryAction: UIAction { [weak self] _ in
            guard let self else { return }
            if wechat {
                self.savePrompt(for: code)
            } else if let url = code.alipayURL {
                self.openAlipay(url, recipient: code.recipient)
            }
        })
        button.titleLabel?.adjustsFontSizeToFitWidth = true
        button.titleLabel?.minimumScaleFactor = 0.7
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        let stack = UIStackView(arrangedSubviews: [title, image, recipient, button])
        stack.axis = .vertical; stack.spacing = 10; stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 16),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -14)
        ])
        return card
    }

    @objc private func tappedQRCode(_ gesture: UITapGestureRecognizer) {
        guard let tag = gesture.view?.tag, allCodes.indices.contains(tag) else { return }
        let preview = SupportQRPreviewViewController(code: allCodes[tag])
        let navigation = UINavigationController(rootViewController: preview)
        navigation.modalPresentationStyle = .pageSheet
        present(navigation, animated: true)
    }

    private func savePrompt(for code: SupportQRCode) {
        guard let image = code.image else { return }
        let prompt = UIAlertController(title: CWL("保存收款码图片？"),
            message: CWL("保存 {1} 的{2}收款码到系统相册。", [code.recipient, code.method]), preferredStyle: .alert)
        prompt.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
        prompt.addAction(UIAlertAction(title: CWL("保存到相册"), style: .default) { [weak self] _ in
            guard let self, !self.savingQRCode else { return }
            self.savingQRCode = true
            SupportPhotoSaver.save(image, recipient: code.recipient, from: self) { [weak self] in self?.savingQRCode = false }
        })
        present(prompt, animated: true)
    }

    @objc private func heldQRCode(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began, let tag = gesture.view?.tag, allCodes.indices.contains(tag) else { return }
        savePrompt(for: allCodes[tag])
    }

    private func openAlipay(_ url: URL, recipient: String) {
        UIApplication.shared.open(url) { [weak self] opened in
            guard !opened else { return }
            DispatchQueue.main.async {
                self?.showNotice(CWL("未能打开支付宝"), CWL("请稍后重试，也可以轻点 {1} 的收款码查看并从相册中选择。", [recipient]))
            }
        }
    }

    private func showNotice(_ title: String, _ message: String) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: CWL("好"), style: .default))
        present(alert, animated: true)
    }

}
