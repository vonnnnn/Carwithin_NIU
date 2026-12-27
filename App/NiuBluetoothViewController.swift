import CoreImage
import CoreVideo
import CoreBluetooth
import UIKit
import UniformTypeIdentifiers
import PhotosUI

private extension CBPeripheral {
    func writeNiuPacket(_ data: Data, for characteristic: CBCharacteristic, type: CBCharacteristicWriteType) {
        RawPacketTrace.shared.recordBLE(tx: true, data: data)
        writeValue(data, for: characteristic, type: type)
    }
}

private final class BluetoothProtocolPillLabel: UILabel {
    private let insets = UIEdgeInsets(top: 3, left: 8, bottom: 3, right: 8)

    override func drawText(in rect: CGRect) {
        super.drawText(in: rect.inset(by: insets))
    }

    override var intrinsicContentSize: CGSize {
        let size = super.intrinsicContentSize
        return CGSize(width: size.width + insets.left + insets.right,
                      height: size.height + insets.top + insets.bottom)
    }
}

/// A self-contained saved-device row: tap to select, long-press to edit and
/// swipe left to reveal edit/delete actions. It never performs a full-swipe delete.
private final class SavedBluetoothPresetRowView: UIView, UIGestureRecognizerDelegate {
    private static let rows = NSHashTable<SavedBluetoothPresetRowView>.weakObjects()
    private let contentContainer = UIView()
    private let actionsStack = UIStackView()
    private let actionWidth: CGFloat
    private let onTap: () -> Void
    private let onEdit: (() -> Void)?
    private let onDelete: (() -> Void)?
    private let onLongPress: (() -> Void)?
    private var panGesture: UIPanGestureRecognizer?
    private var offset: CGFloat = 0
    private var panStartOffset: CGFloat = 0

    init(content: UIView, onTap: @escaping () -> Void,
         onEdit: (() -> Void)?, onDelete: (() -> Void)?, onLongPress: (() -> Void)? = nil) {
        self.onTap = onTap
        self.onEdit = onEdit
        self.onDelete = onDelete
        self.onLongPress = onLongPress
        let actionCount = (onEdit == nil ? 0 : 1) + (onDelete == nil ? 0 : 1)
        let buttonSize: CGFloat = 50
        let actionSpacing: CGFloat = 10
        let actionMargin: CGFloat = 10
        let actionStackWidth = CGFloat(actionCount) * buttonSize
            + CGFloat(max(0, actionCount - 1)) * actionSpacing
        self.actionWidth = actionCount > 0 ? actionStackWidth + actionMargin * 2 : 0
        super.init(frame: .zero)
        Self.rows.add(self)
        translatesAutoresizingMaskIntoConstraints = false
        backgroundColor = .clear
        layer.cornerRadius = 14
        layer.cornerCurve = .continuous
        clipsToBounds = true

        contentContainer.translatesAutoresizingMaskIntoConstraints = false
        contentContainer.backgroundColor = .secondarySystemGroupedBackground
        contentContainer.layer.cornerRadius = 14
        contentContainer.layer.cornerCurve = .continuous
        contentContainer.clipsToBounds = true
        addSubview(contentContainer)
        content.translatesAutoresizingMaskIntoConstraints = false
        contentContainer.addSubview(content)
        NSLayoutConstraint.activate([
            contentContainer.leadingAnchor.constraint(equalTo: leadingAnchor),
            contentContainer.trailingAnchor.constraint(equalTo: trailingAnchor),
            contentContainer.topAnchor.constraint(equalTo: topAnchor),
            contentContainer.bottomAnchor.constraint(equalTo: bottomAnchor),
            content.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor),
            content.topAnchor.constraint(equalTo: contentContainer.topAnchor),
            content.bottomAnchor.constraint(equalTo: contentContainer.bottomAnchor),
        ])

        if actionCount > 0 {
            actionsStack.axis = .horizontal
            actionsStack.distribution = .fillEqually
            actionsStack.alignment = .fill
            actionsStack.spacing = actionSpacing
            actionsStack.translatesAutoresizingMaskIntoConstraints = false
            addSubview(actionsStack)
            NSLayoutConstraint.activate([
                actionsStack.leadingAnchor.constraint(equalTo: trailingAnchor, constant: actionMargin),
                actionsStack.centerYAnchor.constraint(equalTo: centerYAnchor),
                actionsStack.widthAnchor.constraint(equalToConstant: actionStackWidth),
                actionsStack.heightAnchor.constraint(equalToConstant: buttonSize),
                heightAnchor.constraint(greaterThanOrEqualToConstant: buttonSize),
            ])
            if onDelete != nil {
                let delete = actionButton(title: CWL("删除"), color: .systemRed)
                delete.addAction(UIAction { [weak self] _ in
                    self?.close(animated: false)
                    self?.onDelete?()
                }, for: .touchUpInside)
                actionsStack.addArrangedSubview(delete)
            }
            if onEdit != nil {
                let edit = actionButton(title: CWL("编辑"), color: .systemBlue)
                edit.addAction(UIAction { [weak self] _ in
                    self?.close(animated: false)
                    self?.onEdit?()
                }, for: .touchUpInside)
                actionsStack.addArrangedSubview(edit)
            }
            let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
            pan.delegate = self
            pan.maximumNumberOfTouches = 1
            contentContainer.addGestureRecognizer(pan)
            panGesture = pan
        }
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        if onLongPress != nil {
            let hold = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
            hold.minimumPressDuration = 0.45
            contentContainer.addGestureRecognizer(hold)
            tap.require(toFail: hold)
        }
        contentContainer.addGestureRecognizer(tap)

        isAccessibilityElement = true
        accessibilityTraits = .button
        var customActions: [UIAccessibilityCustomAction] = []
        if onEdit != nil {
            customActions.append(UIAccessibilityCustomAction(name: CWL("编辑")) { [weak self] _ in
                self?.close(animated: false)
                self?.onEdit?()
                return true
            })
        }
        if onDelete != nil {
            customActions.append(UIAccessibilityCustomAction(name: CWL("删除")) { [weak self] _ in
                self?.close(animated: false)
                self?.onDelete?()
                return true
            })
        }
        if !customActions.isEmpty { accessibilityCustomActions = customActions }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private func actionButton(title: String, color: UIColor) -> UIButton {
        let button = UIButton(type: .system)
        button.setTitle(title, for: .normal)
        button.setTitleColor(.white, for: .normal)
        button.titleLabel?.font = UIFontMetrics(forTextStyle: .footnote).scaledFont(
            for: UIFont.systemFont(ofSize: 13), maximumPointSize: 16)
        button.titleLabel?.adjustsFontForContentSizeCategory = true
        button.titleLabel?.adjustsFontSizeToFitWidth = true
        button.titleLabel?.minimumScaleFactor = 0.75
        button.backgroundColor = color
        button.layer.cornerRadius = 15
        button.layer.cornerCurve = .continuous
        button.clipsToBounds = true
        button.accessibilityLabel = title
        return button
    }

    func close(animated: Bool) {
        setOpen(false, animated: animated)
    }

    private func setOpen(_ open: Bool, animated: Bool) {
        updateOffset(open ? actionWidth : 0, animated: animated)
    }

    private func updateOffset(_ newOffset: CGFloat, animated: Bool = false) {
        offset = newOffset
        let apply = {
            let shift = CGAffineTransform(translationX: -newOffset, y: 0)
            self.contentContainer.transform = shift
            self.actionsStack.transform = shift
        }
        guard animated else {
            apply()
            return
        }
        UIView.animate(withDuration: 0.2, delay: 0, options: [.beginFromCurrentState, .curveEaseOut]) {
            apply()
        }
    }

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        guard gesture.state == .ended else { return }
        if offset > 0 {
            close(animated: true)
            return
        }
        onTap()
    }

    @objc private func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began else { return }
        close(animated: false)
        onLongPress?()
    }

    @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
        guard actionWidth > 0 else { return }
        let current = gesture.translation(in: self)
        switch gesture.state {
        case .began:
            panStartOffset = offset
            closeOtherRows()
        case .changed:
            if NiuBLERowSwipePolicy.isVerticalDominant(dx: Double(current.x), dy: Double(current.y)) {
                updateOffset(0, animated: false)
                return
            }
            let raw = panStartOffset - current.x
            updateOffset(min(max(raw, 0), actionWidth))
        case .ended, .cancelled, .failed:
            let velocity = gesture.velocity(in: self).x
            let shouldOpen: Bool
            if gesture.state == .cancelled || gesture.state == .failed {
                shouldOpen = offset > actionWidth / 2
            } else if NiuBLERowSwipePolicy.isVerticalDominant(dx: Double(current.x), dy: Double(current.y)) {
                shouldOpen = false
            } else if velocity < -400 {
                shouldOpen = true
            } else if velocity > 400 {
                shouldOpen = false
            } else {
                shouldOpen = offset > actionWidth / 3
            }
            setOpen(shouldOpen, animated: true)
        default:
            break
        }
    }

    private func closeOtherRows() {
        for row in Self.rows.allObjects where row !== self {
            row.close(animated: false)
        }
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let panGesture, gestureRecognizer === panGesture else { return true }
        let translation = panGesture.translation(in: self)
        let velocity = panGesture.velocity(in: self)
        return NiuBLERowSwipePolicy.shouldBegin(
            dx: Double(translation.x), dy: Double(translation.y),
            vx: Double(velocity.x), vy: Double(velocity.y))
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        // 不要和页面滚动手势并行识别，避免斜向下滑同时展开左滑按钮。
        return false
    }

    override func accessibilityActivate() -> Bool {
        if offset > 0 {
            close(animated: true)
            return true
        }
        onTap()
        return true
    }
}

/// Shared by Settings and the BLE sheet. Opening the account page does not open Bluetooth.
final class NiuAccountController: UIViewController {
    private enum VehicleSelectionMode {
        case signIn
        case updateTicket(target: NiuKqiCredentialRefreshTarget, sessionGeneration: UInt64)
    }
    var applyRecommendation: ((NiuProjectionRecommendation) -> Bool)?
    var beforeChange: (() -> Void)?
    var onChange: (() -> Void)?
    private let account = UITextField()
    private let password = UITextField()
    private let region = UISegmentedControl(items: [CWL("国内"), CWL("海外")])
    private let stack = UIStackView()
    private let vehicles = UIStackView()
    private let status = UILabel()
    var canSwitchVehicle: () -> Bool = { true }
    private let saved = UILabel()
    private let savedRow = UIButton(type: .custom)
    private let savedDetail = UILabel()
    private let switchHint = UILabel()
    private let switchStatus = UILabel()
    private let retryVehicles = UIButton(type: .system)
    private var vehicleListTask: Task<Void, Never>?
    private var loginVehicles: [NiuKqiBoundVehicle] = []
    private let summary = UIStackView()
    private let updateCard = UIStackView()
    private let removeCard = UIStackView()
    private let updateHint = UILabel()
    private let features = UIStackView()
    private let reveal = UIButton(type: .system)
    private let login = UIButton(type: .system)
    private let update = UIButton(type: .system)
    private let remove = UIButton(type: .system)
    private let keepRow = UIStackView()
    private let keepSwitch = UISwitch()
    private let keepNotice = UILabel()
    private let autoReloginRow = UIStackView()
    private let autoReloginSwitch = UISwitch()
    private let autoReloginNotice = UILabel()
    private var task: Task<Void, Never>?
    private var session: NiuKqiCloudSession?
    private var busy = false
    private var selectionMode: VehicleSelectionMode = .signIn
    private var operationSequence: UInt64 = 0

    override func viewDidLoad() {
        super.viewDidLoad()
        title = CWL("小牛账号")
        view.backgroundColor = .systemGroupedBackground
        let scroll = UIScrollView()
        scroll.keyboardDismissMode = .interactive
        scroll.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scroll)
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.axis = .vertical
        stack.spacing = 14
        scroll.addSubview(stack)
        let guide = scroll.contentLayoutGuide
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            stack.topAnchor.constraint(equalTo: guide.topAnchor, constant: 20),
            stack.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -20),
            stack.bottomAnchor.constraint(equalTo: guide.bottomAnchor, constant: -28),
            stack.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor, constant: -40)
        ])
        func card(_ section: UIStackView) {
            section.axis = .vertical
            section.spacing = 12
            section.isLayoutMarginsRelativeArrangement = true
            section.directionalLayoutMargins = .init(top: 16, leading: 16, bottom: 16, trailing: 16)
            section.backgroundColor = .secondarySystemGroupedBackground
            section.layer.cornerRadius = 18
            section.layer.cornerCurve = .continuous
            stack.addArrangedSubview(section)
        }
        func caption(_ text: String, symbol: String) -> UIStackView {
            let label = UILabel()
            label.font = .preferredFont(forTextStyle: .subheadline)
            label.textColor = .secondaryLabel
            label.text = text
            label.numberOfLines = 0
            let icon = UIImageView(image: UIImage(systemName: symbol))
            icon.tintColor = .secondaryLabel
            icon.setContentHuggingPriority(.required, for: .horizontal)
            let row = UIStackView(arrangedSubviews: [icon, label])
            row.alignment = .center
            row.spacing = 8
            return row
        }
        let form = UIStackView()
        card(form)
        form.addArrangedSubview(caption(CWL("账号区域"), symbol: "globe"))
        saved.font = .preferredFont(forTextStyle: .headline)
        saved.numberOfLines = 0
        region.selectedSegmentIndex = 0
        region.addTarget(self, action: #selector(resetSelection), for: .valueChanged)
        form.addArrangedSubview(region)
        account.placeholder = CWL("小牛账号")
        account.textContentType = .username
        password.placeholder = CWL("密码")
        password.textContentType = .password
        password.isSecureTextEntry = true
        account.returnKeyType = .next
        account.addAction(UIAction { [weak self] _ in self?.password.becomeFirstResponder() }, for: .editingDidEndOnExit)
        password.returnKeyType = .go
        password.addAction(UIAction { [weak self] _ in self?.signIn() }, for: .editingDidEndOnExit)
        reveal.frame = CGRect(x: 0, y: 0, width: 48, height: 44)
        reveal.widthAnchor.constraint(equalToConstant: 48).isActive = true
        reveal.heightAnchor.constraint(equalToConstant: 44).isActive = true
        reveal.setPreferredSymbolConfiguration(.init(pointSize: 16, weight: .medium), forImageIn: .normal)
        reveal.tintColor = .secondaryLabel
        reveal.setImage(UIImage(systemName: "eye"), for: .normal)
        reveal.accessibilityLabel = CWL("显示密码")
        reveal.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.password.isSecureTextEntry.toggle()
            self.updateReveal()
        }, for: .touchUpInside)
        password.rightView = reveal
        password.rightViewMode = .always
        for field in [account, password] {
            field.autocapitalizationType = .none
            field.autocorrectionType = .no
            field.font = .preferredFont(forTextStyle: .body)
            field.adjustsFontForContentSizeCategory = true
            field.backgroundColor = .tertiarySystemFill
            field.layer.cornerRadius = 12
            field.leftViewMode = .always
            let accessory = UIView(frame: CGRect(x: 0, y: 0, width: 46, height: 44))
            let symbol = field === account ? "person.circle.fill" : "lock.fill"
            let config = UIImage.SymbolConfiguration(pointSize: field === account ? 20 : 17, weight: .medium)
            let icon = UIImageView(image: UIImage(systemName: symbol, withConfiguration: config))
            icon.tintColor = .secondaryLabel
            icon.translatesAutoresizingMaskIntoConstraints = false
            accessory.addSubview(icon)
            NSLayoutConstraint.activate([
                accessory.widthAnchor.constraint(equalToConstant: 46),
                accessory.heightAnchor.constraint(equalToConstant: 44),
                icon.centerXAnchor.constraint(equalTo: accessory.centerXAnchor),
                icon.centerYAnchor.constraint(equalTo: accessory.centerYAnchor)
            ])
            field.leftView = accessory
            field.heightAnchor.constraint(greaterThanOrEqualToConstant: 50).isActive = true
            field.addTarget(self, action: #selector(resetSelection), for: .editingChanged)
            form.addArrangedSubview(field)
        }
        let keepLabel = UILabel()
        keepLabel.text = CWL("保持登录")
        keepLabel.font = .preferredFont(forTextStyle: .subheadline)
        keepRow.axis = .horizontal
        keepRow.alignment = .center
        keepRow.spacing = 8
        keepRow.addArrangedSubview(keepLabel)
        keepRow.addArrangedSubview(UIView())
        keepSwitch.isOn = NiuKqiCloudKeepLogin.isEnabled()
        keepSwitch.accessibilityLabel = CWL("保持登录")
        keepSwitch.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            NiuKqiCloudKeepLogin.setEnabled(self.keepSwitch.isOn)
            if !self.keepSwitch.isOn {
                NiuKqiCloudKeepLogin.setAutoReloginEnabled(false)
            }
            self.updateKeepLoginNotice()
        }, for: .valueChanged)
        keepRow.addArrangedSubview(keepSwitch)
        stack.insertArrangedSubview(keepRow, at: min(1, stack.arrangedSubviews.count))
        keepNotice.font = .preferredFont(forTextStyle: .footnote)
        keepNotice.textColor = .secondaryLabel
        keepNotice.numberOfLines = 0
        stack.insertArrangedSubview(keepNotice, at: min(2, stack.arrangedSubviews.count))
        let autoReloginLabel = UILabel()
        autoReloginLabel.text = CWL("自动重新登录")
        autoReloginLabel.font = .preferredFont(forTextStyle: .subheadline)
        autoReloginRow.axis = .horizontal
        autoReloginRow.alignment = .center
        autoReloginRow.spacing = 8
        autoReloginRow.addArrangedSubview(autoReloginLabel)
        autoReloginRow.addArrangedSubview(UIView())
        autoReloginSwitch.isOn = NiuKqiCloudKeepLogin.isAutoReloginEnabled()
        autoReloginSwitch.accessibilityLabel = CWL("自动重新登录")
        autoReloginSwitch.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            guard NiuKqiCloudKeepLogin.isEnabled() else {
                self.autoReloginSwitch.isOn = false
                self.updateKeepLoginNotice()
                return
            }
            NiuKqiCloudKeepLogin.setAutoReloginEnabled(self.autoReloginSwitch.isOn)
            self.updateKeepLoginNotice()
        }, for: .valueChanged)
        autoReloginRow.addArrangedSubview(autoReloginSwitch)
        stack.insertArrangedSubview(autoReloginRow, at: min(3, stack.arrangedSubviews.count))
        autoReloginNotice.font = .preferredFont(forTextStyle: .footnote)
        autoReloginNotice.textColor = .secondaryLabel
        autoReloginNotice.numberOfLines = 0
        stack.insertArrangedSubview(autoReloginNotice, at: min(4, stack.arrangedSubviews.count))
        updateKeepLoginNotice()
        var style = UIButton.Configuration.filled()
        style.cornerStyle = .large
        style.buttonSize = .large
        login.configuration = style
        login.setTitle(CWL("登录并获取车辆"), for: .normal)
        login.addAction(UIAction { [weak self] _ in self?.signIn() }, for: .touchUpInside)
        form.addArrangedSubview(login)
        status.numberOfLines = 0
        status.font = .preferredFont(forTextStyle: .subheadline)
        status.textColor = .secondaryLabel
        status.isHidden = true
        form.addArrangedSubview(status)
        vehicles.axis = .vertical
        vehicles.spacing = 8
        form.addArrangedSubview(vehicles)
        vehicles.isHidden = true
        let note = UILabel()
        note.text = CWL("自动读取绑定车辆。仅在本机钥匙串保存所选车辆的蓝牙凭据和投屏能力，不保存账号密码。切换车辆会替换旧凭据。")
        note.textColor = .secondaryLabel
        note.numberOfLines = 0
        note.font = .preferredFont(forTextStyle: .footnote)
        stack.addArrangedSubview(note)
        card(summary)
        summary.addArrangedSubview(caption(CWL("本机已保存"), symbol: "checkmark.shield"))
        switchHint.text = CWL("切换") + " ›"
        switchHint.font = .preferredFont(forTextStyle: .subheadline)
        switchHint.textColor = .systemBlue
        switchHint.setContentHuggingPriority(.required, for: .horizontal)
        switchHint.setContentCompressionResistancePriority(.required, for: .horizontal)
        let titleLine = UIStackView(arrangedSubviews: [saved, switchHint])
        titleLine.alignment = .firstBaseline
        titleLine.spacing = 8
        savedDetail.font = saved.font
        savedDetail.numberOfLines = 0
        let labels = UIStackView(arrangedSubviews: [titleLine, savedDetail])
        labels.axis = .vertical
        labels.isUserInteractionEnabled = false
        labels.translatesAutoresizingMaskIntoConstraints = false
        savedRow.addSubview(labels)
        NSLayoutConstraint.activate([
            labels.topAnchor.constraint(equalTo: savedRow.topAnchor),
            labels.leadingAnchor.constraint(equalTo: savedRow.leadingAnchor),
            labels.trailingAnchor.constraint(equalTo: savedRow.trailingAnchor),
            labels.bottomAnchor.constraint(equalTo: savedRow.bottomAnchor)
        ])
        savedRow.showsMenuAsPrimaryAction = true
        summary.addArrangedSubview(savedRow)
        switchStatus.numberOfLines = 0
        switchStatus.font = .preferredFont(forTextStyle: .footnote)
        switchStatus.textColor = .secondaryLabel
        switchStatus.isHidden = true
        summary.addArrangedSubview(switchStatus)
        retryVehicles.setTitle(CWL("车辆列表读取失败，点此重试"), for: .normal)
        retryVehicles.addAction(UIAction { [weak self] _ in self?.loadVehicleMenu() }, for: .touchUpInside)
        summary.addArrangedSubview(retryVehicles)
        summary.addArrangedSubview(caption(CWL("账号车辆配置"), symbol: "list.bullet"))
        features.axis = .vertical
        features.spacing = 10
        summary.addArrangedSubview(features)
        let detail = UILabel()
        detail.text = CWL("云端配置仅供参考。手机热点需单独验证，改装仪表以实测为准。")
        detail.font = .preferredFont(forTextStyle: .footnote)
        detail.textColor = .secondaryLabel
        detail.numberOfLines = 0
        summary.addArrangedSubview(detail)
        update.setTitle(CWL("更新票据"), for: .normal)
        update.setTitleColor(.systemBlue, for: .normal)
        update.addAction(UIAction { [weak self] _ in self?.updateTicket() }, for: .touchUpInside)
        card(updateCard)
        updateCard.addArrangedSubview(update)
        updateHint.font = .preferredFont(forTextStyle: .footnote)
        updateHint.textColor = .secondaryLabel
        updateHint.numberOfLines = 0
        updateHint.isHidden = true
        updateCard.addArrangedSubview(updateHint)
        remove.setTitle(CWL("移除"), for: .normal)
        remove.setTitleColor(.systemRed, for: .normal)
        remove.addAction(UIAction { [weak self] _ in
            guard let self, !self.busy else { return }
            let alert = UIAlertController(title: CWL("移除本机车辆凭据？"),
                message: CWL("下次使用蓝牙需重新登录。小牛账号绑定和仪表预设会保留。"), preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
            alert.addAction(UIAlertAction(title: CWL("移除"), style: .destructive) { [weak self] _ in
                guard let self, !self.busy else { return }
                self.resetSelection()
                self.beforeChange?()
                let ok = NiuKqiCredentialVault.shared.clear()
                self.status.isHidden = false
                self.status.text = ok ? CWL("本机凭据已移除") : CWL("未能移除，请解锁后重试。")
                self.refresh()
                self.onChange?()
            })
            self.present(alert, animated: true)
        }, for: .touchUpInside)
        card(removeCard)
        removeCard.addArrangedSubview(remove)
        for (section, button) in [(updateCard, update), (removeCard, remove)] {
            section.directionalLayoutMargins = .init(top: 4, leading: 16, bottom: 4, trailing: 16)
            section.spacing = 4
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        }
        refresh()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        loadVehicleMenu()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        clearVehicleMenu()
        task?.cancel()
        task = nil
        operationSequence &+= 1
        password.text = ""
        password.isSecureTextEntry = true
        updateReveal()
        resetSelection()
        setBusy(false)
    }

    private func updateReveal() {
        let secure = password.isSecureTextEntry
        reveal.setImage(UIImage(systemName: secure ? "eye" : "eye.slash"), for: .normal)
        reveal.accessibilityLabel = secure ? CWL("显示密码") : CWL("隐藏密码")
    }

    private func updateKeepLoginNotice() {
        keepSwitch.isOn = NiuKqiCloudKeepLogin.isEnabled()
        let autoRelogin = NiuKqiCloudKeepLogin.isAutoReloginEnabled()
        autoReloginSwitch.isOn = autoRelogin
        autoReloginSwitch.isEnabled = NiuKqiCloudKeepLogin.isEnabled() && !busy
        keepSwitch.isEnabled = !busy
        if !NiuKqiCloudKeepLogin.isEnabled() {
            keepNotice.text = CWL("保持登录已关闭：登录令牌仅保存在本次运行内，不写入钥匙串；关闭 App 后需重新登录。")
            autoReloginNotice.text = CWL("自动重新登录已关闭：需先开启保持登录。")
        } else if NiuKqiCloudKeepLogin.isMemoryOnly() {
            keepNotice.text = CWL("已尝试保持登录，但当前签名无法访问钥匙串：会话仅本次有效，不会落明文；请使用有钥匙串权限的签名后重试。")
            autoReloginNotice.text = autoRelogin
                ? CWL("已开启自动重新登录：下次登录会加密保存账号和密码 MD5 摘要，仅在登录令牌失效时尝试重新登录。密码摘要可用于登录，请妥善保护本机。")
                : CWL("自动重新登录已关闭：不会保存账号或密码摘要。开启后会在下次登录时加密保存账号和密码 MD5 摘要，仅在登录令牌失效时尝试重新登录。")
        } else {
            keepNotice.text = CWL("开启后，登录令牌保存在本机钥匙串中。登录有效时可直接切换绑定车辆，无需再次输入密码。关闭后清除已存令牌。")
            autoReloginNotice.text = autoRelogin
                ? CWL("已开启自动重新登录：下次登录会加密保存账号和密码 MD5 摘要，仅在登录令牌失效时尝试重新登录。密码摘要可用于登录，请妥善保护本机。")
                : CWL("自动重新登录已关闭：不会保存账号或密码摘要。开启后会在下次登录时加密保存账号和密码 MD5 摘要，仅在登录令牌失效时尝试重新登录。")
        }
    }

    private func clearVehicleMenu() {
        vehicleListTask?.cancel()
        vehicleListTask = nil
        savedRow.menu = nil
        savedRow.isUserInteractionEnabled = false
        savedRow.accessibilityTraits = .staticText
        switchHint.isHidden = true
        savedDetail.isHidden = true
        switchStatus.isHidden = true
        retryVehicles.isHidden = true
        saved.text = NiuKqiCredentialVault.shared.selectedVehicle().map { NiuKqiBoundVehicle.savedSummary($0) }
        savedRow.accessibilityLabel = saved.text
    }

    private func loadVehicleMenu(known: [NiuKqiBoundVehicle]? = nil) {
        clearVehicleMenu()
        guard !busy, let target = NiuKqiCredentialVault.shared.refreshTarget() else { return }
        if NiuKqiCloudMemorySession.current() == nil {
            NiuKqiCloudKeepLogin.restore(mac: target.normalizedMac)
        }
        guard let login = NiuKqiCloudMemorySession.current(), login.isUsable() else { return }
        vehicleListTask = Task { @MainActor [weak self] in
            do {
                let list: [NiuKqiBoundVehicle]
                if let known { list = known }
                else { list = try await NiuKqiCloud.fetchBoundVehicles(login.session) }
                guard let self, !Task.isCancelled, !self.busy,
                      login.generation == NiuKqiCloudMemorySession.currentGeneration(),
                      target.normalizedMac == NiuKqiCredentialVault.shared.refreshTarget()?.normalizedMac else { return }
                let fleet = NiuKqiBoundVehicle.switchable(list, currentSN: login.sn)
                guard !fleet.isEmpty else { return }
                let lines = self.saved.text?.split(separator: "\n", maxSplits: 1) ?? []
                if lines.count == 2 {
                    self.saved.text = String(lines[0])
                    self.savedDetail.text = String(lines[1])
                    self.savedDetail.isHidden = false
                }
                self.switchHint.isHidden = false
                self.savedRow.accessibilityTraits = .button
                self.savedRow.accessibilityLabel = [self.savedRow.accessibilityLabel, CWL("切换车辆")].compactMap { $0 }.joined(separator: "，")
                self.savedRow.menu = UIMenu(title: CWL("我的车辆"), children: fleet.map { car in
                    let current = car.sn == login.sn
                    let action = UIAction(title: car.selectionLabel, attributes: current ? .disabled : [],
                                          state: current ? .on : .off) { [weak self] _ in
                        guard !current else { return }
                        self?.switchVehicle(car, login: login, fleet: fleet)
                    }
                    return action
                })
                self.savedRow.isUserInteractionEnabled = true
            } catch {
                guard let self, !Task.isCancelled, !self.busy,
                      login.generation == NiuKqiCloudMemorySession.currentGeneration() else { return }
                self.retryVehicles.isHidden = false
            }
        }
    }

    private func switchVehicle(_ car: NiuKqiBoundVehicle, login: NiuKqiCloudMemorySnapshot,
                               fleet: [NiuKqiBoundVehicle]) {
        guard !busy, car.sn != login.sn, fleet.contains(car) else { return }
        view.endEditing(true)
        switchStatus.isHidden = false
        guard canSwitchVehicle() else {
            switchStatus.text = CWL("请先停止投屏并断开仪表，再切换车辆。")
            return
        }
        guard login.isUsable(), login.generation == NiuKqiCloudMemorySession.currentGeneration(),
              let target = NiuKqiCredentialVault.shared.refreshTarget() else {
            switchStatus.text = CWL("登录状态已变化，请重新打开账号页或登录。")
            return
        }
        saveVehicle(car, cloud: login.session, fleet: fleet, switchingFrom: target, generation: login.generation)
    }

    private func refresh() {
        updateKeepLoginNotice()
        let vehicle = NiuKqiCredentialVault.shared.projectionSummary()
        clearVehicleMenu()
        summary.isHidden = vehicle == nil
        updateCard.isHidden = vehicle == nil
        removeCard.isHidden = vehicle == nil
        updateHint.isHidden = true
        features.arrangedSubviews.forEach { $0.removeFromSuperview() }
        guard let vehicle else { return }
        features.addArrangedSubview(recommendationCard(vehicle))
        let panel = UILabel()
        panel.font = .preferredFont(forTextStyle: .subheadline)
        panel.numberOfLines = 0
        panel.text = CWL("仪表分辨率") + " · " + (vehicle.panel ?? CWL("未知"))
        features.addArrangedSubview(panel)
        let flags = vehicle.flags
        for (key, title) in NiuKqiCloud.projectionLabels {
            let name = UILabel()
            name.text = CWL(title)
            name.numberOfLines = 0
            let label = UILabel()
            label.text = flags[key].map { $0 ? CWL("支持") : CWL("不支持") } ?? CWL("未知")
            label.textColor = flags[key] == true ? .systemGreen : .secondaryLabel
            label.setContentCompressionResistancePriority(.required, for: .horizontal)
            name.font = .preferredFont(forTextStyle: .subheadline)
            label.font = name.font
            let row = UIStackView(arrangedSubviews: [name, label])
            row.spacing = 12
            features.addArrangedSubview(row)
        }
    }

    private func recommendationCard(_ vehicle: NiuKqiCredentialVault.ProjectionSummary) -> UIView {
        let advice = NiuProjectionRecommendation.suggest(label: vehicle.label, panel: vehicle.panel, flags: vehicle.flags)
        let card = UIStackView()
        card.axis = .vertical
        card.spacing = 6
        card.backgroundColor = UIColor.systemBlue.withAlphaComponent(0.08)
        card.layer.cornerRadius = 12
        card.isLayoutMarginsRelativeArrangement = true
        card.directionalLayoutMargins = .init(top: 12, leading: 12, bottom: 12, trailing: 12)
        @discardableResult
        func line(_ text: String, _ style: UIFont.TextStyle, _ color: UIColor = .label) -> UILabel {
            let label = UILabel()
            label.font = .preferredFont(forTextStyle: style)
            label.adjustsFontForContentSizeCategory = true
            label.text = text
            label.textColor = color
            label.numberOfLines = 0
            card.addArrangedSubview(label)
            return label
        }
        line(CWL("推荐投屏方式"), .caption1, .secondaryLabel)
        line(advice.title, .headline)
        if let preview = advice.preview { line(preview, .subheadline) }
        line(advice.guidance, .footnote, .secondaryLabel)
        guard let preset = advice.preset, let preview = advice.preview, applyRecommendation != nil else { return card }
        let apply = UIButton(type: .system)
        apply.configuration = .tinted()
        apply.setTitle(CWL("应用推荐设置"), for: .normal)
        card.addArrangedSubview(apply)
        let result = line("", .footnote, .secondaryLabel)
        result.isHidden = true
        apply.addAction(UIAction { [weak self, weak result] _ in
            guard let self, !self.busy else { return }
            var note = CWL("将切换当前输出并应用车型预设和连接方式，不会自动连接。改装仪表可保留原设置。")
            if preset.standardVideoDefaults != nil && NiuVideoSettings.load().frameRate == .automatic {
                note += "\n" + CWL("将保留当前动态帧率。")
            }
            let alert = UIAlertController(title: CWL("应用推荐设置？"),
                                          message: advice.title + "\n" + preview + "\n\n" + note,
                                          preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: CWL("保留原设置"), style: .cancel))
            alert.addAction(UIAlertAction(title: CWL("应用"), style: .default) { [weak self, weak result] _ in
                guard let self, !self.busy else { return }
                guard vehicle == NiuKqiCredentialVault.shared.projectionSummary() else {
                    self.refresh()
                    return
                }
                let ok = self.applyRecommendation?(advice) == true
                result?.text = ok ? CWL("已应用，可在输出设置中调整。") : CWL("请先停止投屏和连接，再应用推荐设置。")
                result?.isHidden = false
            })
            self.present(alert, animated: true)
        }, for: .touchUpInside)
        return card
    }

    @objc private func resetSelection() {
        session = nil
        loginVehicles = []
        selectionMode = .signIn
        vehicles.arrangedSubviews.forEach { $0.removeFromSuperview() }
        vehicles.isHidden = true
        status.isHidden = true
        status.text = nil
    }

    private func beginOperation() -> UInt64 {
        operationSequence &+= 1
        return operationSequence
    }

    private func isCurrentOperation(_ operation: UInt64) -> Bool {
        operation == operationSequence
    }

    private func setBusy(_ value: Bool) {
        busy = value
        login.configuration?.showsActivityIndicator = value
        if value { status.isHidden = false }
        for control: UIControl in [account, password, reveal, login, update, remove, region,
                                   keepSwitch] {
            control.isEnabled = !value
        }
        autoReloginSwitch.isEnabled = !value && NiuKqiCloudKeepLogin.isEnabled()
        vehicles.isUserInteractionEnabled = !value
        savedRow.isUserInteractionEnabled = !value && savedRow.menu != nil
        retryVehicles.isEnabled = !value
    }

    private func signIn() {
        guard !busy else { return }
        view.endEditing(true)
        resetSelection()
        clearVehicleMenu()
        NiuKqiCloudMemorySession.clear()
        let user = account.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let pass = password.text ?? ""
        let selectedRegion: NiuKqiRegion = region.selectedSegmentIndex == 0 ? .domestic : .overseas
        password.text = ""
        password.isSecureTextEntry = true
        updateReveal()
        setBusy(true)
        status.text = CWL("正在获取车辆…")
        let operation = beginOperation()
        task = Task { @MainActor [weak self] in
            var signedIn = false
            do {
                let cloud = try await NiuKqiCloud.login(
                    account: user, password: pass, region: selectedRegion,
                    passwordFallback: NiuKqiCloudKeepLogin.isAutoReloginEnabled()
                )
                try Task.checkCancellation()
                signedIn = true
                let list = try await NiuKqiCloud.fetchBoundVehicles(cloud)
                guard let self, self.isCurrentOperation(operation), !Task.isCancelled else { return }
                self.setBusy(false)
                guard let first = list.first else {
                    self.status.text = CWL("此账号下未找到车辆。请在小牛电动 App 中确认车辆已绑定后重试。")
                    return
                }
                self.session = cloud
                self.selectionMode = .signIn
                self.loginVehicles = list
                if list.count == 1 { self.chooseVehicle(first); return }
                self.vehicles.isHidden = false
                self.status.text = CWL("按车型和 SN 尾号选择车辆")
                for vehicle in list {
                    let button = UIButton(type: .system)
                    var config = UIButton.Configuration.tinted()
                    config.title = vehicle.selectionLabel
                    config.titleLineBreakMode = .byWordWrapping
                    config.buttonSize = .large
                    button.configuration = config
                    button.contentHorizontalAlignment = .leading
                    button.addAction(UIAction { [weak self] _ in self?.chooseVehicle(vehicle) }, for: .touchUpInside)
                    self.vehicles.addArrangedSubview(button)
                }
            } catch {
                guard let self, self.isCurrentOperation(operation), !Task.isCancelled else { return }
                self.setBusy(false)
                self.status.text = signedIn
                    ? self.vehicleListFailure(error)
                    : CWL("登录失败，请检查账号、密码、区域和网络。")
            }
        }
    }

    private func vehicleListFailure(_ error: Error) -> String {
        let summary = NiuKqiCloud.vehicleListFailureMessage(error)
        NiuBluetoothViewController.recordDiagnosticEvent(.photoStage("小牛账户 · " + summary))
        return CWL(summary)
    }

    private func updateTicket() {
        guard !busy else { return }
        view.endEditing(true)
        updateHint.isHidden = true
        guard let target = NiuKqiCredentialVault.shared.refreshTarget() else {
            refresh()
            status.isHidden = false
            status.text = CWL("本机没有已保存车辆凭据，无法更新票据。")
            return
        }
        if NiuKqiCloudMemorySession.current() == nil {
            NiuKqiCloudKeepLogin.restore(mac: target.normalizedMac)
        }
        if let memory = NiuKqiCloudMemorySession.current() {
            if memory.isUsable() {
                beginCredentialRefresh(cloud: memory.session, sn: memory.sn, target: target,
                                       cloudGeneration: memory.generation, fromMemory: true)
                return
            }
            NiuKqiCloudMemorySession.invalidate(ifGeneration: memory.generation)
        }
        beginUpdateSignIn(target: target)
    }

    private func beginUpdateSignIn(target: NiuKqiCredentialRefreshTarget) {
        guard !busy else { return }
        view.endEditing(true)
        let user = account.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let pass = password.text ?? ""
        guard !user.isEmpty, !pass.isEmpty else {
            resetSelection()
            status.isHidden = false
            status.text = CWL("登录已失效或未登录。请填写小牛账号、密码并选择区域，再点“更新票据”。")
            updateHint.text = status.text
            updateHint.isHidden = false
            return
        }
        let selectedRegion: NiuKqiRegion = region.selectedSegmentIndex == 0 ? .domestic : .overseas
        resetSelection()
        clearVehicleMenu()
        NiuKqiCloudMemorySession.clear()
        password.text = ""
        password.isSecureTextEntry = true
        updateReveal()
        let sessionGeneration = NiuKqiCloudMemorySession.currentGeneration()
        selectionMode = .updateTicket(target: target, sessionGeneration: sessionGeneration)
        let operation = beginOperation()
        setBusy(true)
        status.text = CWL("正在登录并更新票据…")
        task = Task { @MainActor [weak self] in
            var signedIn = false
            do {
                let cloud = try await NiuKqiCloud.login(
                    account: user, password: pass, region: selectedRegion,
                    passwordFallback: NiuKqiCloudKeepLogin.isAutoReloginEnabled()
                )
                try Task.checkCancellation()
                signedIn = true
                let list = try await NiuKqiCloud.fetchBoundVehicles(cloud)
                try Task.checkCancellation()
                guard let self, self.isCurrentOperation(operation), !Task.isCancelled else { return }
                guard NiuKqiCloudMemorySession.currentGeneration() == sessionGeneration else {
                    self.setBusy(false)
                    self.resetSelection()
                    self.status.isHidden = false
                    self.status.text = CWL("云端登录状态已变化，未更新票据。")
                    return
                }
                self.setBusy(false)
                guard let first = list.first else {
                    self.resetSelection()
                    self.status.isHidden = false
                    self.status.text = CWL("此账号下未找到车辆。请在小牛电动 App 中确认车辆已绑定后重试。")
                    return
                }
                self.session = cloud
                self.selectionMode = .updateTicket(target: target, sessionGeneration: sessionGeneration)
                if list.count == 1 { self.chooseVehicle(first); return }
                self.vehicles.isHidden = false
                self.status.text = CWL("按车型和 SN 尾号选择要更新票据的车辆")
                for vehicle in list {
                    let button = UIButton(type: .system)
                    var config = UIButton.Configuration.tinted()
                    config.title = vehicle.selectionLabel
                    config.titleLineBreakMode = .byWordWrapping
                    config.buttonSize = .large
                    button.configuration = config
                    button.contentHorizontalAlignment = .leading
                    button.addAction(UIAction { [weak self] _ in self?.chooseVehicle(vehicle) }, for: .touchUpInside)
                    self.vehicles.addArrangedSubview(button)
                }
            } catch {
                guard let self, self.isCurrentOperation(operation), !Task.isCancelled else { return }
                self.setBusy(false)
                self.resetSelection()
                self.status.isHidden = false
                self.status.text = signedIn
                    ? self.vehicleListFailure(error)
                    : CWL("登录失败，请检查账号、密码、区域和网络。")
            }
        }
    }

    private func beginCredentialRefresh(cloud: NiuKqiCloudSession,
                                        sn: String,
                                        target: NiuKqiCredentialRefreshTarget,
                                        cloudGeneration: UInt64,
                                        fromMemory: Bool) {
        guard !busy else { return }
        let operation = beginOperation()
        setBusy(true)
        status.text = CWL("正在更新票据…")
        task = Task { @MainActor [weak self] in
            do {
                let fresh = try await NiuKqiCloud.fetchBySerial(cloud, sn: sn)
                try Task.checkCancellation()
                guard let self, self.isCurrentOperation(operation), !Task.isCancelled else { return }
                self.finishCredentialRefresh(fresh, cloud: cloud, sn: sn, target: target,
                                             cloudGeneration: cloudGeneration, operation: operation,
                                             fromMemory: fromMemory)
            } catch {
                guard let self, self.isCurrentOperation(operation), !Task.isCancelled else { return }
                self.setBusy(false)
                if fromMemory {
                    if NiuKqiCloud.isDefinitiveAuthFailure(error) {
                        NiuKqiCloudMemorySession.invalidate(ifGeneration: cloudGeneration)
                        self.resetSelection()
                        self.status.isHidden = false
                        self.status.text = CWL("登录已失效或云端请求失败。请填写小牛账号、密码并选择区域，再点“更新票据”。")
                        self.updateHint.text = self.status.text
                        self.updateHint.isHidden = false
                    } else {
                        self.status.isHidden = false
                        self.status.text = CWL("暂时无法更新票据，原凭据已保留。请检查网络后重试。")
                        self.updateHint.text = self.status.text
                        self.updateHint.isHidden = false
                        self.refresh()
                        self.loadVehicleMenu()
                    }
                } else {
                    self.status.isHidden = false
                    self.status.text = CWL("车辆凭据获取失败，原凭据已保留。请重试。")
                }
            }
        }
    }

    private func finishCredentialRefresh(_ fresh: NiuKqiCredentials,
                                         cloud: NiuKqiCloudSession,
                                         sn: String,
                                         target: NiuKqiCredentialRefreshTarget,
                                         cloudGeneration: UInt64,
                                         operation: UInt64,
                                         fromMemory: Bool) {
        guard isCurrentOperation(operation), !Task.isCancelled else { return }
        guard NiuKqiCloudMemorySession.currentGeneration() == cloudGeneration else {
            finishUpdateFailure(CWL("云端登录状态已变化，未更新票据。"),
                                resettingSelection: true, reload: false)
            return
        }
        guard NiuKqiCredentialVault.shared.refreshTarget() == target else {
            finishUpdateFailure(CWL("已保存车辆已变化或已移除，未更新票据。"),
                                resettingSelection: true, reload: true)
            return
        }
        guard fresh.normalizedMac == target.normalizedMac else {
            if fromMemory {
                NiuKqiCloudMemorySession.invalidate(ifGeneration: cloudGeneration)
            }
            finishUpdateFailure(fromMemory
                ? CWL("云端返回的车辆与已保存车辆不一致，未更新。请填写保存车辆所属账号、密码并选择区域，再点“更新票据”。")
                : CWL("所选车辆与已保存车辆不一致，未更新票据。请选择已保存车辆，或使用该车辆所属账号重新登录后再点“更新票据”。"),
                resettingSelection: fromMemory, reload: false)
            return
        }
        guard fresh.validForStorage else {
            finishUpdateFailure(CWL("云端返回的车辆凭据无效，原凭据已保留。"),
                                resettingSelection: true, reload: false)
            return
        }
        beforeChange?()
        guard isCurrentOperation(operation),
              NiuKqiCloudMemorySession.currentGeneration() == cloudGeneration else {
            finishUpdateFailure(CWL("云端登录状态已变化，未更新票据。"),
                                resettingSelection: true, reload: false)
            return
        }
        switch NiuKqiCredentialVault.shared.updateSameVehicle(fresh, target: target) {
        case .updated:
            NiuKqiCloudMemorySession.set(session: cloud, sn: sn)
            resetSelection()
            setBusy(false)
            refresh()
            loadVehicleMenu()
            onChange?()
            status.isHidden = false
            status.text = CWL("票据已更新，连接对应车辆后可启动授权。")
            updateHint.text = status.text
            updateHint.isHidden = false
        case .missing, .vehicleChanged:
            finishUpdateFailure(CWL("已保存车辆已变化或已移除，未更新票据。"),
                                resettingSelection: true, reload: true)
        case .mismatchedVehicle:
            if fromMemory {
                NiuKqiCloudMemorySession.invalidate(ifGeneration: cloudGeneration)
            }
            finishUpdateFailure(fromMemory
                ? CWL("云端返回的车辆与已保存车辆不一致，未更新。请填写保存车辆所属账号、密码并选择区域，再点“更新票据”。")
                : CWL("所选车辆与已保存车辆不一致，未更新票据。请选择已保存车辆，或使用该车辆所属账号重新登录后再点“更新票据”。"),
                resettingSelection: fromMemory, reload: false)
        case .invalidCredential:
            finishUpdateFailure(CWL("云端返回的车辆凭据无效，原凭据已保留。"),
                                resettingSelection: true, reload: false)
        case .writeFailed:
            finishUpdateFailure(CWL("票据更新失败，原凭据已保留。请检查钥匙串权限后重试。"),
                                resettingSelection: true, reload: false)
        }
    }

    private func finishUpdateFailure(_ message: String,
                                     resettingSelection: Bool,
                                     reload: Bool) {
        if resettingSelection { resetSelection() }
        setBusy(false)
        if reload { refresh() }
        status.isHidden = false
        status.text = message
    }

    private func chooseVehicle(_ vehicle: NiuKqiBoundVehicle) {
        guard !busy, let session else { return }
        switch selectionMode {
        case .updateTicket(let target, let sessionGeneration):
            beginCredentialRefresh(cloud: session, sn: vehicle.sn, target: target,
                                   cloudGeneration: sessionGeneration, fromMemory: false)
            return
        case .signIn:
            break
        }
        saveVehicle(vehicle, cloud: session, fleet: loginVehicles)
    }

    private func saveVehicle(_ vehicle: NiuKqiBoundVehicle, cloud session: NiuKqiCloudSession,
                             fleet: [NiuKqiBoundVehicle], switchingFrom target: NiuKqiCredentialRefreshTarget? = nil,
                             generation: UInt64? = nil) {
        setBusy(true)
        if target != nil { switchStatus.text = CWL("正在切换车辆…") }
        status.text = CWL("正在保存车辆凭据…")
        let operation = beginOperation()
        task = Task { @MainActor [weak self] in
            do {
                var credentials = try await NiuKqiCloud.fetchBySerial(session, sn: vehicle.sn)
                try Task.checkCancellation()
                let info = await NiuKqiCloud.fetchFeatures(session, vehicle: vehicle)
                credentials.projectionFeatures = (credentials.projectionFeatures ?? [:]).merging(info.flags) { _, new in new }
                credentials.panelSize = info.panel
                guard let self, self.isCurrentOperation(operation), !Task.isCancelled else { return }
                credentials.vehicleLabel = vehicle.selectionLabel
                if let generation {
                    guard self.canSwitchVehicle(), session.isUsable(), credentials.validForStorage,
                          generation == NiuKqiCloudMemorySession.currentGeneration(),
                          target == NiuKqiCredentialVault.shared.refreshTarget() else {
                        self.setBusy(false)
                        self.switchStatus.text = CWL("登录或车辆状态已变化，未切换。请重新打开账号页。")
                        self.status.isHidden = true
                        return
                    }
                }
                let oldPreset = target == nil ? nil : NiuKqiCredentialVault.shared.boundPeerDigest()
                let oldIdentity = target == nil ? nil : NiuKqiCredentialVault.shared.savedCloudSOCIdentity()
                self.beforeChange?()
                guard NiuKqiCredentialVault.shared.store(credentials, switchingFrom: target) else {
                    if target != nil { self.switchStatus.text = CWL("切换失败，已保留原车。") }
                    self.status.text = CWL("保存失败，请检查钥匙串权限或车辆信息。")
                    self.setBusy(false)
                    return
                }
                if target != nil {
                    NiuBLEPreset.switchVehicle(previousIdentity: oldIdentity, previousDigest: oldPreset)
                }
                NiuKqiCloudMemorySession.set(session: session, sn: vehicle.sn,
                                             newBinding: target != nil)
                self.resetSelection()
                self.setBusy(false)
                self.refresh()
                self.loadVehicleMenu(known: fleet)
                self.onChange?()
                self.status.isHidden = false
                self.status.text = CWL("凭据已保存，连接对应车辆后可启动授权。")
            } catch {
                guard let self, self.isCurrentOperation(operation), !Task.isCancelled else { return }
                self.setBusy(false)
                if target != nil {
                    self.switchStatus.text = CWL("切换失败，已保留原车。请检查网络、登录和车辆绑定状态。")
                }
                self.status.text = CWL("车辆凭据获取失败，请确认车辆和账号绑定状态。")
            }
        }
    }
}

private enum NiuBLENotificationPhase: Equatable {
    case off
    case subscribing
    case listening
    case stopping
    case stopped
    case timedOut
    case error(String)
}

// The authorized navigation provider protocols live in NiuBLEProjection.swift
// so the transport-neutral module and its smoke tests can exercise them.

enum NiuBLEAuthorizedNavigationError: Error, Equatable {
    case noProvider
    case notListening
    case notReady
    case notAuthorized
    case transportClosed
}

private enum NiuBLECoreBluetoothNavigationChannelError: Error, Equatable {
    case notReady
    case busy
    case invalidFrame
    case invalidated
}

/// One bound CoreBluetooth write channel. It is created only for an explicitly
/// injected provider, validates the live peer/epoch/role on every call, and
/// completes exactly one outstanding write. Legacy JPEG interior chunks may use
/// `.withoutResponse` when the characteristic supports it; control frames, the
/// final chunk and retransmissions stay acknowledged. A stalled unacknowledged
/// write waits for `peripheralIsReady(toSendWriteWithoutResponse:)`.
private final class NiuBLECoreBluetoothNavigationChannel: NiuBLEProjectionNavigationChannel,
                                                            NiuBLEProjectionSelectiveRetransmitChannel {
    let peripheral: CBPeripheral
    let characteristic: CBCharacteristic
    let provider: NiuBLEAuthorizedNavigationProvider
    let epoch: Int

    private struct PendingWrite {
        let token: UInt64
        let frame: Data
        let mode: NiuBLEProjectionWriteMode
        let completion: (Result<Void, Error>) -> Void
    }

    private let generation: UInt32
    private let validation: () -> Bool
    private var pendingWrite: PendingWrite?
    private var nextWriteToken: UInt64 = 0
    private var waitingForReady = false
    private var pendingByteCount = 0
    private var writeStartedAt: Date?
    private var closed = false

    /// Controlled metadata only: byte counts and numeric error codes.
    var onWriteStarted: ((Int) -> Void)?
    var onWriteFinished: ((Int, Int, Int?) -> Void)?

    init(peripheral: CBPeripheral,
         characteristic: CBCharacteristic,
         provider: NiuBLEAuthorizedNavigationProvider,
         epoch: Int,
         generation: UInt32,
         validation: @escaping () -> Bool) {
        self.peripheral = peripheral
        self.characteristic = characteristic
        self.provider = provider
        self.epoch = epoch
        self.generation = generation
        self.validation = validation
    }

    var connectionGeneration: UInt32 { generation }
    var isReady: Bool { !closed && validation() }
    var protocolVersion: Int { provider.protocolVersion }
    var mtu: Int { provider.mtu }
    var navigationControlGate: NiuBLEProjectionNavigationControlGate? {
        provider as? NiuBLEProjectionNavigationControlGate
    }

    var maximumWriteLength: Int {
        guard isReady else { return 0 }
        return peripheral.maximumWriteValueLength(for: .withResponse)
    }

    var supportsWriteWithoutResponse: Bool {
        guard isReady else { return false }
        return characteristic.properties.contains(.writeWithoutResponse)
            && peripheral.maximumWriteValueLength(for: .withoutResponse) > 0
    }

    var maximumWriteLengthWithoutResponse: Int {
        guard isReady else { return 0 }
        return peripheral.maximumWriteValueLength(for: .withoutResponse)
    }

    func encodeNavigationFrame(_ message: NiuBLEProjectionMessage) throws -> Data {
        guard isReady else {
            throw NiuBLECoreBluetoothNavigationChannelError.notReady
        }
        return try provider.encodeNavigationMessage(message)
    }

    var supportsSelectiveRetransmit: Bool {
        guard isReady else { return false }
        let version = provider.protocolVersion
        return (version == 10 || version == 20 ||
                (version == 21 && provider is NiuBLEAuthorizedNavigationModuleProvider))
            && provider is NiuBLEAuthorizedNavigationAckSource
            && provider is NiuBLEAuthorizedNavigationRetransmitAckSource
    }

    /// Builds command 05 only after proving the provider's normal legacy chunk
    /// output matches the validated 04 framing for this exact index/payload.
    /// The returned frame is the NiuBLEImageFrame legacy retransmit frame; there
    /// is no silent fallback to command 04.
    func encodeSelectiveRetransmitChunk(index: UInt16, payload: Data) throws -> Data {
        guard supportsSelectiveRetransmit else {
            throw NiuBLECoreBluetoothNavigationChannelError.invalidFrame
        }
        let target = (provider as? NiuBLEAuthorizedNavigationTargetSource)?.navigationTargetID ?? 0
        do {
            let normal = try provider.encodeNavigationMessage(
                .dataChunk(index: index, payload: payload)
            )
            guard let expectedNormal = NiuBLEImageFrame.chunk(
                    version: provider.protocolVersion,
                    target: target,
                    index: Int(index),
                    retransmit: false,
                    payload: payload
                ),
                normal == expectedNormal,
                let retransmit = NiuBLEImageFrame.chunk(
                    version: provider.protocolVersion,
                    target: target,
                    index: Int(index),
                    retransmit: true,
                    payload: payload
                ),
                retransmit.count == normal.count,
                (provider.protocolVersion == 21 || retransmit.first == 0x05) else {
                throw NiuBLECoreBluetoothNavigationChannelError.invalidFrame
            }
            return retransmit
        } catch let error as NiuBLECoreBluetoothNavigationChannelError {
            throw error
        } catch {
            throw NiuBLECoreBluetoothNavigationChannelError.invalidFrame
        }
    }

    func writeNavigationFrame(_ frame: Data,
                              completion: @escaping (Result<Void, Error>) -> Void) {
        writeNavigationFrame(frame, mode: .acknowledged, completion: completion)
    }

    func writeNavigationFrame(_ frame: Data,
                              mode: NiuBLEProjectionWriteMode,
                              completion: @escaping (Result<Void, Error>) -> Void) {
        precondition(Thread.isMainThread)
        guard isReady else {
            completion(.failure(NiuBLECoreBluetoothNavigationChannelError.notReady))
            return
        }
        guard pendingWrite == nil else {
            completion(.failure(NiuBLECoreBluetoothNavigationChannelError.busy))
            return
        }
        var effectiveMode = mode
        var limit: Int
        var supported: Bool
        switch effectiveMode {
        case .acknowledged:
            limit = peripheral.maximumWriteValueLength(for: .withResponse)
            supported = characteristic.properties.contains(.write)
        case .unacknowledged:
            limit = peripheral.maximumWriteValueLength(for: .withoutResponse)
            supported = characteristic.properties.contains(.writeWithoutResponse)
        }
        if effectiveMode == .unacknowledged, protocolVersion == 21,
           limit <= 0 || !supported || frame.count > limit {
            // Capability or length cannot carry the unacknowledged frame. Nothing was
            // submitted yet, so fall back to a bounded acknowledged write when possible.
            let ackLimit = peripheral.maximumWriteValueLength(for: .withResponse)
            let ackSupported = characteristic.properties.contains(.write)
            if ackSupported, ackLimit > 0, !frame.isEmpty, frame.count <= ackLimit {
                effectiveMode = .acknowledged
                limit = ackLimit
                supported = true
            }
        }
        guard limit > 0, !frame.isEmpty, frame.count <= limit, supported else {
            completion(.failure(NiuBLECoreBluetoothNavigationChannelError.invalidFrame))
            return
        }
        nextWriteToken &+= 1
        let write = PendingWrite(token: nextWriteToken,
                                 frame: frame,
                                 mode: effectiveMode,
                                 completion: completion)
        pendingWrite = write
        pendingByteCount = frame.count
        writeStartedAt = Date()
        onWriteStarted?(frame.count)
        if write.mode == .unacknowledged && !peripheral.canSendWriteWithoutResponse {
            waitingForReady = true
            return
        }
        perform(write)
    }

    private func perform(_ write: PendingWrite) {
        guard pendingWrite?.token == write.token, !closed, isReady else {
            finish(write.token, error: NiuBLECoreBluetoothNavigationChannelError.invalidated)
            return
        }
        switch write.mode {
        case .acknowledged:
            waitingForReady = false
            peripheral.writeNiuPacket(write.frame, for: characteristic, type: .withResponse)
        case .unacknowledged:
            guard peripheral.canSendWriteWithoutResponse else {
                waitingForReady = true
                return
            }
            waitingForReady = false
            peripheral.writeNiuPacket(write.frame, for: characteristic, type: .withoutResponse)
            // A without-response write has no didWriteValue callback; acceptance
            // by CoreBluetooth is the transport-level completion, not an image ACK.
            finish(write.token, error: nil)
        }
    }

    func didWriteValue(for characteristic: CBCharacteristic, error: Error?) {
        precondition(Thread.isMainThread)
        guard characteristic === self.characteristic,
              let write = pendingWrite,
              write.mode == .acknowledged else { return }
        finish(write.token, error: error)
    }

    func peripheralIsReady() {
        precondition(Thread.isMainThread)
        guard !closed,
              let write = pendingWrite,
              write.mode == .unacknowledged,
              waitingForReady else { return }
        perform(write)
    }

    func cancelPendingNavigationWrite() {
        if Thread.isMainThread {
            cancelPendingOnMain()
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.cancelPendingOnMain()
            }
        }
    }

    func invalidate() {
        precondition(Thread.isMainThread)
        closed = true
        waitingForReady = false
        guard let write = pendingWrite else { return }
        finish(write.token,
               error: NiuBLECoreBluetoothNavigationChannelError.invalidated,
               report: false)
    }

    private func cancelPendingOnMain() {
        guard let write = pendingWrite else { return }
        finish(write.token,
               error: NiuBLECoreBluetoothNavigationChannelError.invalidated,
               report: false)
    }

    private func finish(_ token: UInt64, error: Error?, report: Bool = true) {
        guard let write = pendingWrite, write.token == token else { return }
        pendingWrite = nil
        waitingForReady = false
        let elapsed = writeStartedAt.map { Int(max(0, Date().timeIntervalSince($0)) * 1000) } ?? 0
        writeStartedAt = nil
        if report {
            onWriteFinished?(pendingByteCount, elapsed, (error as NSError?)?.code)
        }
        if let error {
            write.completion(.failure(error))
            return
        }
        guard isReady else {
            write.completion(.failure(NiuBLECoreBluetoothNavigationChannelError.invalidated))
            return
        }
        write.completion(.success(()))
    }
}

/// A scan target is independent of GATT discovery and vehicle authorization.
struct NiuBLEPreset: Codable {
    let name: String
    let digest: String
    var associatedModel: NiuPhotoModel? {
        guard let rawValue = NiuBLEPresetMetadata.associatedModel(for: digest) else { return nil }
        return NiuPhotoModel(rawValue: rawValue)
    }
    static func associatedPresets(with model: NiuPhotoModel) -> [Self] {
        let bound = NiuKqiCredentialVault.shared.boundPeerDigest()
        return all.filter { $0.associatedModel == model }.sorted { lhs, rhs in
            let left = lhs.digest == bound ? 0 : 1
            let right = rhs.digest == bound ? 0 : 1
            if left != right { return left < right }
            return lhs.name < rhs.name
        }
    }
    private static let listKey = "niu.ble.presets.v1"
    private static let activeKey = "niu.ble.selected.v1"
    static var all: [Self] {
        guard let data = UserDefaults.standard.data(forKey: listKey) else { return [] }
        return (try? JSONDecoder().decode([Self].self, from: data)) ?? []
    }
    static var selected: Self? {
        let digest = UserDefaults.standard.string(forKey: activeKey)
        return all.first { $0.digest == digest }
    }
    static func select(_ item: Self?) {
        UserDefaults.standard.set(item?.digest, forKey: activeKey)
    }
    static var previousBindings: [String: String] {
        let saved = Set(all.map(\.digest))
        let history = UserDefaults.standard.dictionary(forKey: "niu.ble.vehicleSelections.v1") as? [String: String] ?? [:]
        return history.filter { saved.contains($0.value) }
    }

    static func rememberVerifiedWheelPair(_ target: NiuWheelPairingTarget) -> Bool {
        guard selected?.digest == target.preset,
              let summary = NiuKqiCredentialVault.shared.projectionSummary(),
              summary.vehicleDigest == target.vehicle, summary.boundPeerDigest == target.preset else { return false }
        let old = previousBindings
        var history = old.filter { $0.value != target.preset }
        history[target.vehicle] = target.preset
        if history != old { UserDefaults.standard.set(history, forKey: "niu.ble.vehicleSelections.v1") }
        return true
    }

    // Restore only a previously bound preset. A preset alone never grants BLE authorization.
    static func switchVehicle(previousIdentity: String?, previousDigest: String?) {
        let key = "niu.ble.vehicleSelections.v1"
        let presets = all
        var selections = previousBindings
        if let previousIdentity, let previousDigest, presets.contains(where: { $0.digest == previousDigest }) {
            selections[previousIdentity] = previousDigest
        }
        UserDefaults.standard.set(selections, forKey: key)
        let digest = NiuKqiCredentialVault.shared.savedCloudSOCIdentity().flatMap { selections[$0] }
        select(presets.first { $0.digest == digest })
    }

    func save(select: Bool = true) {
        let items = [self] + Self.all.filter { $0.digest != digest }
        guard let data = try? JSONEncoder().encode(items) else { return }
        UserDefaults.standard.set(data, forKey: Self.listKey)
        if select { Self.select(self) }
    }
    func forget() {
        if Self.selected?.digest == digest { Self.select(nil) }
        let items = Self.all.filter { $0.digest != digest }
        UserDefaults.standard.set(try? JSONEncoder().encode(items), forKey: Self.listKey)
        NiuBLEPresetMetadata.clear(for: digest)
        NiuBLETransportProfileStore().removeAll(for: digest)
        let key = "niu.ble.vehicleSelections.v1"
        if let selections = UserDefaults.standard.dictionary(forKey: key) as? [String: String] {
            UserDefaults.standard.set(selections.filter { $0.value != digest }, forKey: key)
        }
    }
}

final class NiuWheelCaptureControlsView: UIView {
    private let statusLabel = UILabel()
    private let startButton = UIButton(type: .system)
    private let stopButton = UIButton(type: .system)
    private let exportButton = UIButton(type: .system)
    private let warningLabel = UILabel()
    private let exportMessageLabel = UILabel()
    var presentShare: ((UIViewController) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        statusLabel.font = .preferredFont(forTextStyle: .footnote)
        statusLabel.textColor = .secondaryLabel
        statusLabel.numberOfLines = 0
        warningLabel.font = .preferredFont(forTextStyle: .footnote)
        warningLabel.textColor = .systemOrange
        warningLabel.numberOfLines = 0
        warningLabel.text = CWL("注意：导出文件包含完整原始字节（HEX），可能含敏感信息，请仅在私密环境查看和分享。")
        exportMessageLabel.font = .preferredFont(forTextStyle: .footnote)
        exportMessageLabel.textColor = .systemRed
        exportMessageLabel.numberOfLines = 0
        exportMessageLabel.isHidden = true
        for (button, title) in [(startButton, CWL("开始抓取")),
                                (stopButton, CWL("停止抓取")),
                                (exportButton, CWL("导出抓取文本"))] {
            button.setTitle(title, for: .normal)
            button.titleLabel?.font = .preferredFont(forTextStyle: .footnote)
            button.titleLabel?.adjustsFontSizeToFitWidth = true
            button.layer.borderColor = UIColor.systemBlue.cgColor
            button.layer.borderWidth = 1
            button.layer.cornerRadius = 8
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: 40).isActive = true
        }
        startButton.addAction(UIAction { [weak self] _ in
            NiuWheelCapture.shared.start()
            self?.update()
        }, for: .touchUpInside)
        stopButton.addAction(UIAction { [weak self] _ in
            NiuWheelCapture.shared.stop()
            self?.update()
        }, for: .touchUpInside)
        exportButton.addAction(UIAction { [weak self] _ in
            self?.export()
        }, for: .touchUpInside)
        let buttons = UIStackView(arrangedSubviews: [startButton, stopButton, exportButton])
        buttons.axis = .horizontal
        buttons.spacing = 8
        buttons.distribution = .fillEqually
        let stack = UIStackView(arrangedSubviews: [statusLabel, buttons, warningLabel, exportMessageLabel])
        stack.axis = .vertical
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        NotificationCenter.default.addObserver(self, selector: #selector(changed),
                                               name: NiuWheelCaptureRecorder.didChangeNotification, object: nil)
        update()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func changed() { update() }

    func update() {
        let capture = NiuWheelCapture.shared
        var text = CWL("魔术轮抓取：{1} · 放大 {2} · 缩小 {3} · 未知通知 {4}", [
            capture.isCapturing ? CWL("抓取中") : CWL("已停止"),
            String(capture.zoomInCount), String(capture.zoomOutCount), String(capture.unknownCount)
        ])
        text += "\n" + CWL("蓝牙：") + capture.liveStatusText
        text += "\n" + CWL("界面仅预览最近 {1} 条，导出包含截至点击时本次会话的全部通知。", [String(capture.capacity)])
        if let last = capture.entries.last {
            text += "\n" + CWL("最近：") + last
        }
        statusLabel.text = text
        startButton.isEnabled = !capture.isCapturing
        stopButton.isEnabled = capture.isCapturing
        exportButton.isEnabled = true
    }

    private func export() {
        exportMessageLabel.isHidden = true
        let text = NiuWheelCapture.shared.exportText()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("CarWithin-Magic-Wheel-capture-\(UUID().uuidString).txt")
        do {
            try Data(text.utf8).write(to: url, options: [.atomic, .completeFileProtection])
        } catch {
            exportMessageLabel.text = CWL("导出失败：无法生成临时文件（错误码 {1}）。",
                                          [String((error as NSError).code)])
            exportMessageLabel.isHidden = false
            return
        }
        let activity = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        activity.completionWithItemsHandler = { _, _, _, _ in
            try? FileManager.default.removeItem(at: url)
        }
        if let popover = activity.popoverPresentationController {
            popover.sourceView = exportButton
            popover.sourceRect = exportButton.bounds
            popover.permittedArrowDirections = .any
        }
        presentShare?(activity)
    }
}

final class NiuBluetoothViewController: UIViewController, CBCentralManagerDelegate, CBPeripheralDelegate {
    /// Which entry opened the page. Diagnostics keeps the scan flow first; the experiment page
    /// leads with the offline preview and Bluetooth parameters. Neither mode auto-scans or sends.
    enum PresentationMode: Equatable {
        case diagnostics
        case projectionExperiment
        case singleImageTest
        case presets
        case bluetoothManagement
        case networkProvisioning
        case wheelAuxiliary
    }
    var presentationMode: PresentationMode = .diagnostics
    /// 当前是否为「小牛蓝牙投屏」输出；Wi-Fi 投屏下不得把蓝牙机型当作“当前车型”。
    var isNiuBluetoothOutput: (() -> Bool)?
    private var isNiuBluetoothOutputActive: Bool { isNiuBluetoothOutput?() ?? false }
    private var managesBluetoothPresets: Bool {
        presentationMode == .presets || presentationMode == .bluetoothManagement
    }
    var onProjectionChange: (() -> Void)?
    var canContinueProjectionInBackground: (() -> Bool)?
    var onConfirmedJPEG: ((Data?) -> Void)?
    private var pendingOutputJPEG: Data?
    private var singleFrame = false
    private var forceNextFrame = false
    var canRefreshOutput: Bool {
        !isDisposed && !liveReconnectActive && liveSessionController.state.isAuthorized &&
            currentProjectionFrameProvider != nil &&
            (livePhotoID != nil ? !singleFrame && !forceNextFrame : livePhotoButton.isEnabled)
    }
    /// 来源选择变化或独立投屏启动后，刷新已挂载蓝牙页使用的 provider 与按钮状态。
    func reloadProjectionSourceBinding() {
        guard isViewLoaded else { return }
        updateImageTransferControls(preserveStatus: true)
        onProjectionChange?()
    }

    func refreshOutput() {
        guard canRefreshOutput else { return }
        allowVersionMismatchPromptOnExplicitRetry()
        photoAutoStart.cancel()
        if livePhotoID != nil {
            forceNextFrame = true
            onProjectionChange?()
            return
        }
        guard let provider = navigationProvider, isNavigationProviderLive(provider) else { return }
        let id = UUID()
        singleFrame = true
        livePhotoID = id
        photoSource = provider
        lastPhoto = nil
        armV21SlowPhotoSessionIfNeeded()
        updateImageTransferControls()
        capturePhoto(id)
    }
    func transferStatsSnapshot(nowMilliseconds: Int) -> NiuBLETransferStatsSnapshot? {
        liveStats.snapshot(nowMilliseconds: nowMilliseconds)
    }
    func startHomeScan() {
        guard (presentationMode == .projectionExperiment || presentationMode == .singleImageTest ||
               presentationMode == .networkProvisioning || presentationMode == .wheelAuxiliary), !startedHomeScan else { return }
        if presentationMode == .wheelAuxiliary, Self.hasActiveController(otherThan: self) {
            setStatus(CWL("已有其他蓝牙连接页面或会话，未启动魔术轮辅助连接。"))
            return
        }
        startedHomeScan = true
        scanTarget = NiuBLEPreset.selected
        if presentationMode == .networkProvisioning {
            guard let gate = provisioningGate, gate.isActive,
                  !gate.presetDigest.isEmpty,
                  NiuKqiCredentialVault.shared.selectedVehicle() == gate.accountVehicle,
                  provisioningEnvironmentIsCurrent() else {
                if let gate = provisioningGate, gate.isActive {
                    gate.fail(CWL("小牛账户车辆、蓝牙预设或精确绑定目标已变化，未自动连接或发送密码。"), reason: .vehicleMismatch)
                    reportProvisioningState(gate.state)
                }
                return
            }
            scanTarget = NiuBLEPreset(name: gate.presetName, digest: gate.presetDigest)
            provisioningAuthorizedNotified = false
            startScanRequested()
            DispatchQueue.main.asyncAfter(deadline: .now() + 35) { [weak self] in
                guard let self, let gate = self.provisioningGate, gate.isAwaitingConnection else { return }
                gate.expire()
                self.reportProvisioningState(.timedOut)
                self.stopScan()
                if let peripheral = self.connectedPeripheral ?? self.connectingPeripheral {
                    self.central?.cancelPeripheralConnection(peripheral)
                }
                self.finishConnectionState(reason: 1)
            }
            return
        }
        if presentationMode == .singleImageTest {
            guard scanTarget != nil else {
                setStatus(CWL("请先在「蓝牙预设」中选择自动连接的仪表。"))
                return
            }
            guard NiuKqiCredentialVault.shared.selectedVehicle() != nil else {
                setStatus(CWL("请先登录小牛账户并选择车辆。"))
                return
            }
        }
        if presentationMode == .wheelAuxiliary {
            guard scanTarget != nil else {
                setStatus(CWL("请先在「蓝牙预设」中选择自动连接的仪表。"))
                return
            }
            guard NiuKqiCredentialVault.shared.selectedVehicle() != nil else {
                setStatus(CWL("请先登录小牛账户并选择车辆。"))
                return
            }
            recordConnection("魔术轮辅助连接：开始查找所选蓝牙预设")
        }
        startScanRequested()
    }
    var projectionStatus: String {
        if isDisposed { return CWL("蓝牙未连接") }
        if versionMismatchPromptPresented { return CWL("等待确认蓝牙版本") }
        if livePhotoID != nil && !singleFrame && !liveReconnectActive {
            if let overridden = liveAutoSwitchOverrideStrategy, overridden != .automatic {
                return CWL("正在连续发送 · 已自动切换为{1}", [String(describing: overridden.title)])
            }
            return CWL("正在连续发送")
        }
        if photoAutoStart.pendingEpoch != nil { return CWL("已授权，等待图片通道和首帧") }
        if liveSessionController.state.isAuthorized { return CWL("车辆已授权") }
        if liveReconnectActive { return CWL("正在自动重连") }
        if connectedPeripheral != nil { return CWL("蓝牙已连接") }
        if connectingPeripheral != nil { return CWL("正在连接仪表") }
        return isScanning ? CWL("正在扫描") : CWL("蓝牙未连接")
    }
    func closeProjection() {
        if !isDisposed, !(presentationMode == .wheelAuxiliary && canRetainWheelAuxiliary?() == true) {
            disposeBluetooth()
        }
        if presentationMode != .projectionExperiment {
            navigationController?.presentingViewController?.dismiss(animated: true)
        }
    }
    private func recordConnection(_ text: String) {
        appendDiagnosticLog(.photoStage(text))
        onProjectionChange?()
    }
    var onPresetChange: (() -> Void)?
    var onOpenBluetoothManagement: (() -> Void)?
    var currentLinkModeProvider: (() -> NiuWifiLinkMode?)?
    private let presetList = UIStackView()
    private let vehicleBoundList = UIStackView()
    private var savedPresetSection: UIStackView?
    private var vehicleBoundSection: UIStackView?
    private var scanTarget: NiuBLEPreset?
    private var presetImageAuthorizationEpoch: Int?
    private var startedHomeScan = false

    private func presetGroup() -> UIStackView {
        let group = UIStackView()
        group.axis = .vertical
        group.backgroundColor = .secondarySystemGroupedBackground
        group.layer.cornerRadius = 16
        group.clipsToBounds = true
        return group
    }

    private func presetRow(_ name: String, detail: String, active: Bool = false, in group: UIStackView) -> UIButton {
        if !group.arrangedSubviews.isEmpty {
            let divider = UIView()
            divider.backgroundColor = .separator
            divider.heightAnchor.constraint(equalToConstant: 0.5).isActive = true
            group.addArrangedSubview(divider)
        }
        var style = UIButton.Configuration.plain()
        style.title = name
        style.subtitle = detail
        style.titleAlignment = .leading
        style.titlePadding = 3
        style.image = UIImage(systemName: active ? "checkmark.circle.fill" : "dot.radiowaves.left.and.right")
        style.imagePadding = 12
        style.baseForegroundColor = .label
        style.imageColorTransformer = UIConfigurationColorTransformer { _ in
            active ? .systemBlue : .secondaryLabel
        }
        style.subtitleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var output = attributes
            output.foregroundColor = .secondaryLabel
            output.font = UIFont.preferredFont(forTextStyle: .footnote)
            return output
        }
        style.contentInsets = .init(top: 12, leading: 16, bottom: 12, trailing: 16)
        let button = UIButton(configuration: style, primaryAction: nil)
        button.contentHorizontalAlignment = .leading
        button.titleLabel?.numberOfLines = 0
        group.addArrangedSubview(button)
        return button
    }

    private func presetVehicleIdentity() -> (summary: NiuKqiCredentialVault.ProjectionSummary,
                                             identity: NiuPresetVehicleIdentity)? {
        guard let summary = NiuKqiCredentialVault.shared.projectionSummary() else { return nil }
        let identity = NiuPresetVehicleIdentity(label: summary.label,
                                                bleName: summary.bleName,
                                                flags: summary.flags,
                                                boundPeerDigest: summary.boundPeerDigest,
                                                protocolVersion: summary.protocolVersion)
        return (summary, identity)
    }

    private func presetCapabilityTags(_ identity: NiuPresetVehicleIdentity,
                                      summary: NiuKqiCredentialVault.ProjectionSummary) -> String {
        let flags = identity.flags
        let mode = currentLinkModeProvider?()
        let peerDigest = connectedPeripheral.flatMap { peripheral -> String? in
            guard peripheral.state == .connected else { return nil }
            return NiuLocalDashboardProfile.hashIdentifier(peripheral.identifier.uuidString)
        }
        let sameDeviceBound = peerDigest != nil &&
            summary.boundPeerDigest == peerDigest &&
            NiuKqiCredentialVault.shared.boundPeerDigest() == peerDigest
        let sessionVerified = liveSessionController.state.isAuthorized &&
            liveSessionBindingMatches() && sameDeviceBound
        let sessionProtocol = sessionVerified ? niuMatch?.protocolVersion : nil
        let providesImage = sessionVerified
            ? liveSessionController.capabilities.contains(.bluetoothNavigation)
            : nil
        let projectionSessionActive = liveHotspot?.projectionSessionIsActive == true
        let imageChannelReady: Bool? = {
            guard sessionVerified, providesImage == true,
                  let bound = liveSessionController.bluetoothNavigationSource,
                  let provider = navigationProvider,
                  (provider as AnyObject) === bound,
                  isNavigationProviderLive(provider),
                  provider is NiuBLEAuthorizedNavigationAckSource,
                  (provider.protocolVersion != 10 && provider.protocolVersion != 20)
                    || provider is NiuBLEAuthorizedNavigationRetransmitAckSource else {
                return false
            }
            return authorizedFileChecksumPolicy != nil
        }()
        return NiuCurrentDeviceCapabilityPolicy.diagnose(
            flags: flags,
            credentialProtocolVersion: summary.protocolVersion,
            hasCredential: true,
            mode: mode,
            sessionProtocolVersion: sessionProtocol,
            sessionAuthorized: liveSessionController.state.isAuthorized,
            sessionBoundToSameDevice: sameDeviceBound,
            sessionProvidesBluetoothNavigation: providesImage,
            projectionSessionActive: projectionSessionActive,
            imageChannelReady: imageChannelReady,
            verifiedFXProTicket: networkProvisioningVerifiedFXProTicket(matches: liveHotspot),
            model: NiuModelStore.load()).tags
    }

    private func refreshPresets() {
        switch presentationMode {
        case .presets:
            refreshSavedBluetoothPresets()
        case .bluetoothManagement:
            refreshPresetManagementList()
        default:
            break
        }
    }

    private func connectedObservedProtocolVersion(for digest: String) -> Int? {
        guard let peripheral = connectedPeripheral, peripheral.state == .connected,
              NiuLocalDashboardProfile.hashIdentifier(peripheral.identifier.uuidString) == digest,
              let version = niuMatch?.protocolVersion,
              NiuBluetoothSettings.validProtocolVersions.contains(version) else { return nil }
        return version
    }

    private func observedProtocolVersion(for digest: String) -> Int? {
        connectedObservedProtocolVersion(for: digest) ?? NiuBLEPresetMetadata.lastProtocol(for: digest)
    }

    private func persistObservedProtocolIfConnected(for digest: String) {
        guard let version = connectedObservedProtocolVersion(for: digest) else { return }
        NiuBLEPresetMetadata.recordGattProtocol(version, for: digest)
    }

    private func savedPresetProtocolBadge(for digest: String) -> (text: String, identified: Bool) {
        let version = observedProtocolVersion(for: digest)
        return (NiuBLEPresetMetadata.protocolLabel(version), version != nil)
    }

    private func savedPresetVerificationLabel(for kind: NiuPresetMatchKind) -> String {
        switch kind {
        case .currentVehicleBound: return CWL("当前车辆 · 已验证")
        case .sameNameUnverified: return CWL("同名待验证")
        case .saved: return CWL("已保存")
        }
    }

    private func savedPresetHintLabel() -> UILabel {
        let label = makePlaceholder(CWL("轻点选中，长按编辑，左滑可编辑或删除。"))
        label.font = .preferredFont(forTextStyle: .footnote)
        label.adjustsFontForContentSizeCategory = true
        return label
    }

    private func savedPresetRowView(
        name: String,
        digest: String,
        active: Bool,
        boundConflict: Bool,
        associatedModel: NiuPhotoModel?,
        note: String?,
        statusNote: String? = nil,
        onTap: @escaping () -> Void,
        onEdit: (() -> Void)? = nil,
        onDelete: (() -> Void)? = nil
    ) -> SavedBluetoothPresetRowView {
        let badge = savedPresetProtocolBadge(for: digest)
        let content = UIStackView()
        content.axis = .vertical
        content.alignment = .fill
        content.spacing = 4
        content.isLayoutMarginsRelativeArrangement = true
        content.directionalLayoutMargins = .init(top: 11, leading: 14, bottom: 11, trailing: 14)

        let nameRow = UIStackView()
        nameRow.axis = .horizontal
        nameRow.alignment = .center
        nameRow.spacing = 8
        let nameLabel = UILabel()
        nameLabel.text = name
        nameLabel.font = .preferredFont(forTextStyle: .headline)
        nameLabel.adjustsFontForContentSizeCategory = true
        nameLabel.textColor = .label
        nameLabel.numberOfLines = 0
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        nameRow.addArrangedSubview(nameLabel)
        let spacer = UIView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        spacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        nameRow.addArrangedSubview(spacer)
        if active {
            let autoLabel = UILabel()
            autoLabel.text = CWL("自动连接")
            autoLabel.font = .preferredFont(forTextStyle: .footnote)
            autoLabel.adjustsFontForContentSizeCategory = true
            autoLabel.textColor = .secondaryLabel
            autoLabel.adjustsFontSizeToFitWidth = true
            autoLabel.minimumScaleFactor = 0.8
            autoLabel.setContentHuggingPriority(.required, for: .horizontal)
            autoLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
            nameRow.addArrangedSubview(autoLabel)
            let check = UIImageView(image: UIImage(systemName: "checkmark.circle.fill"))
            check.tintColor = .systemBlue
            check.contentMode = .center
            check.translatesAutoresizingMaskIntoConstraints = false
            check.widthAnchor.constraint(equalToConstant: 22).isActive = true
            check.heightAnchor.constraint(equalToConstant: 22).isActive = true
            check.setContentHuggingPriority(.required, for: .horizontal)
            check.setContentCompressionResistancePriority(.required, for: .horizontal)
            check.isAccessibilityElement = false
            nameRow.addArrangedSubview(check)
        }
        content.addArrangedSubview(nameRow)

        let protocolRow = UIStackView()
        protocolRow.axis = .horizontal
        protocolRow.alignment = .center
        protocolRow.spacing = 8
        let protocolTitle = UILabel()
        protocolTitle.text = CWL("仪表协议")
        protocolTitle.font = .preferredFont(forTextStyle: .footnote)
        protocolTitle.adjustsFontForContentSizeCategory = true
        protocolTitle.textColor = .secondaryLabel
        protocolRow.addArrangedSubview(protocolTitle)
        let pill = BluetoothProtocolPillLabel()
        pill.text = badge.text
        pill.font = UIFontMetrics(forTextStyle: .caption1).scaledFont(
            for: UIFont.systemFont(ofSize: 12, weight: .semibold))
        pill.adjustsFontForContentSizeCategory = true
        pill.textColor = badge.identified ? .systemBlue : .secondaryLabel
        pill.backgroundColor = badge.identified
            ? UIColor.systemBlue.withAlphaComponent(0.14)
            : UIColor.tertiarySystemFill
        pill.layer.cornerRadius = 6
        pill.layer.cornerCurve = .continuous
        pill.clipsToBounds = true
        pill.setContentHuggingPriority(.required, for: .horizontal)
        pill.setContentCompressionResistancePriority(.required, for: .horizontal)
        protocolRow.addArrangedSubview(pill)
        content.addArrangedSubview(protocolRow)

        func textLabel(_ text: String, color: UIColor = .secondaryLabel) -> UILabel {
            let label = UILabel()
            label.text = text
            label.font = .preferredFont(forTextStyle: .footnote)
            label.adjustsFontForContentSizeCategory = true
            label.textColor = color
            label.numberOfLines = 0
            return label
        }

        if let statusNote, !statusNote.isEmpty {
            content.addArrangedSubview(textLabel(statusNote))
        }
        if boundConflict {
            content.addArrangedSubview(textLabel(CWL("与当前车辆绑定不一致"), color: .systemRed))
        }
        if let associatedModel {
            content.addArrangedSubview(textLabel(CWL("关联机型：{1}", [photoModelDisplayTitle(associatedModel)])))
        }
        if let note, !note.isEmpty {
            content.addArrangedSubview(textLabel(CWL("备注：{1}", [note])))
        }

        let row = SavedBluetoothPresetRowView(content: content, onTap: onTap,
                                              onEdit: onEdit, onDelete: onDelete, onLongPress: onEdit)
        var accessibilityParts: [String] = [name]
        if active { accessibilityParts.append(CWL("自动连接")) }
        accessibilityParts.append(CWL("仪表协议") + " " + badge.text)
        if let statusNote, !statusNote.isEmpty { accessibilityParts.append(statusNote) }
        if boundConflict { accessibilityParts.append(CWL("与当前车辆绑定不一致")) }
        if let associatedModel {
            accessibilityParts.append(CWL("关联机型：{1}", [photoModelDisplayTitle(associatedModel)]))
        }
        if let note, !note.isEmpty { accessibilityParts.append(CWL("备注：{1}", [note])) }
        row.accessibilityLabel = accessibilityParts.joined(separator: " · ")
        row.accessibilityTraits = .button
        if active { row.accessibilityTraits.insert(.selected) }
        if onEdit != nil || onDelete != nil {
            row.accessibilityHint = CWL("轻点选中，长按编辑，左滑可编辑或删除。")
        }
        return row
    }

    private func refreshSavedBluetoothPresets() {
        clear(presetList)
        let selected = NiuBLEPreset.selected
        let items = NiuBLEPreset.all
        if items.isEmpty {
            savedPresetSection?.isHidden = false
            presetList.addArrangedSubview(makePlaceholder(CWL("暂无已保存的蓝牙设备。")))
            let open = UIButton(type: .system)
            open.setTitle(CWL("前往蓝牙管理"), for: .normal)
            open.setTitleColor(.systemBlue, for: .normal)
            open.titleLabel?.font = .preferredFont(forTextStyle: .body)
            open.titleLabel?.numberOfLines = 0
            open.contentHorizontalAlignment = .leading
            open.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
            open.addAction(UIAction { [weak self] _ in
                self?.onOpenBluetoothManagement?()
            }, for: .touchUpInside)
            presetList.addArrangedSubview(open)
            return
        }
        let rows = UIStackView()
        rows.axis = .vertical
        rows.spacing = 8
        let vehicle = presetVehicleIdentity()
        let summaries = NiuPresetTargetPolicy.sortedSaved(
            items.map { NiuPresetSummary(name: $0.name, digest: $0.digest) },
            vehicle: vehicle?.identity)
        for summary in summaries {
            guard let item = items.first(where: { $0.digest == summary.digest }) else { continue }
            let active = selected?.digest == item.digest
            let boundConflict = NiuPresetTargetPolicy.isBoundConflict(
                digest: item.digest, vehicle: vehicle?.identity)
            let row = savedPresetRowView(
                name: item.name,
                digest: item.digest,
                active: active,
                boundConflict: boundConflict,
                associatedModel: item.associatedModel,
                note: NiuBLEPresetMetadata.note(for: item.digest),
                onTap: { [weak self] in
                    guard let self, !active else { return }
                    self.activateSavedBluetoothPreset(item, boundConflict: boundConflict)
                },
                onEdit: { [weak self] in
                    self?.editBluetoothNote(item)
                },
                onDelete: { [weak self] in
                    self?.confirmDeleteBluetoothPreset(item)
                }
            )
            rows.addArrangedSubview(row)
        }
        let container = UIStackView(arrangedSubviews: [rows, savedPresetHintLabel()])
        container.axis = .vertical
        container.spacing = 8
        presetList.addArrangedSubview(container)
        savedPresetSection?.isHidden = false
    }

    private func activateSavedBluetoothPreset(_ item: NiuBLEPreset, boundConflict: Bool) {
        guard boundConflict else {
            selectBluetoothPreset(item)
            return
        }
        let alert = UIAlertController(
            title: item.name,
            message: CWL("此预设与当前车辆已绑定的设备摘要不一致。不会切换车辆或使用当前车辆凭据；仅在你手动确认后设为自动连接。"),
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: CWL("设为自动连接"), style: .default) { [weak self] _ in
            self?.selectBluetoothPreset(item)
        })
        alert.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
        present(alert, animated: true)
    }

    private func selectBluetoothPreset(_ item: NiuBLEPreset) {
        persistObservedProtocolIfConnected(for: item.digest)
        NiuBLEPreset.select(item)
        // Selecting/changing a saved device never changes the active vehicle
        // model or creates a custom preset.
        presetsChanged()
    }

    private func confirmDeleteBluetoothPreset(_ item: NiuBLEPreset) {
        let alert = UIAlertController(
            title: CWL("删除已保存的蓝牙设备？"),
            message: CWL("确认删除「{1}」？仅删除该设备的备注、关联机型、上次协议记录和投屏配置，不影响当前车型或车辆绑定。", [item.name]),
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
        alert.addAction(UIAlertAction(title: CWL("删除"), style: .destructive) { [weak self] _ in
            item.forget()
            self?.presetsChanged()
        })
        present(alert, animated: true)
    }

    private func promptSaveBoundBluetoothPreset(name: String, digest: String) {
        let alert = UIAlertController(
            title: name,
            message: CWL("当前车辆凭据已精确绑定此设备。可保存为蓝牙预设，不会自动连接或改变图片投屏默认预设。"),
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: CWL("保存为预设"), style: .default) { [weak self] _ in
            self?.persistObservedProtocolIfConnected(for: digest)
            NiuBLEPreset(name: name, digest: digest).save(select: false)
            self?.presetsChanged()
        })
        alert.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
        present(alert, animated: true)
    }

    private func photoModelDisplayTitle(_ model: NiuPhotoModel) -> String {
        model.title + (model.isExplicitlyUnverified ? " · " + CWL("未验证") : "")
    }

    private func editBluetoothNote(_ item: NiuBLEPreset) {
        let nameField = UITextField()
        nameField.text = item.name
        nameField.placeholder = item.name
        nameField.clearButtonMode = .whileEditing
        nameField.autocorrectionType = .no
        nameField.autocapitalizationType = .sentences
        let noteField = UITextField()
        noteField.text = NiuBLEPresetMetadata.note(for: item.digest)
        noteField.placeholder = CWL("可留空")
        noteField.clearButtonMode = .whileEditing
        noteField.autocorrectionType = .no
        noteField.autocapitalizationType = .none
        let controller = SettingsPageController(title: CWL("编辑蓝牙")) { [weak self] in
            guard let self else { return [] }
            let model = NiuPhotoModel.current
            let associated = NiuBLEPresetMetadata.associatedModel(for: item.digest)
                .flatMap { NiuPhotoModel(rawValue: $0) }
            var sections: [SettingsSection] = []
            let vehicle = self.presetVehicleIdentity()
            let kind = NiuPresetTargetPolicy.match(presetName: item.name, digest: item.digest,
                                                   vehicle: vehicle?.identity)
            var verificationParts = [self.savedPresetVerificationLabel(for: kind)]
            if NiuPresetTargetPolicy.isBoundConflict(digest: item.digest, vehicle: vehicle?.identity) {
                verificationParts.append(CWL("与当前车辆绑定不一致"))
            }
            var deviceRows: [SettingsRow] = [
                .info(item.name, verificationParts.joined(separator: " · "),
                      icon: ("antenna.radiowaves.left.and.right", .systemBlue)),
                .info(CWL("仪表协议"), self.savedPresetProtocolBadge(for: item.digest).text,
                      icon: ("dot.radiowaves.left.and.right", .systemBlue)),
                .info(CWL("设备标识摘要"), "…\(item.digest.suffix(6))",
                      icon: ("number", .systemGray)),
            ]
            if kind == .currentVehicleBound, let vehicle {
                let tags = self.presetCapabilityTags(vehicle.identity, summary: vehicle.summary)
                if !tags.isEmpty {
                    deviceRows.append(.note(tags, icon: ("info.circle", .systemGray)))
                }
            }
            if NiuBLEPreset.selected?.digest == item.digest {
                deviceRows.append(.action(CWL("关闭自动连接"), icon: ("xmark.circle", .systemRed),
                                          destructive: true) { [weak self] in
                    NiuBLEPreset.select(nil)
                    self?.presetsChanged()
                    self?.reloadTopSettingsPage()
                })
            }
            sections.append(SettingsSection(CWL("设备"), deviceRows))
            sections.append(SettingsSection(
                CWL("本机名称与备注"),
                footer: CWL("仅在本机保存名称与备注，不改变设备摘要、自动连接选择或当前车型；设备身份仍按摘要匹配。"),
                [
                    .field(CWL("本机名称"), nameField, placeholder: item.name),
                    .field(CWL("本机备注"), noteField, placeholder: CWL("可留空")),
                    .action(CWL("清除备注"), icon: ("trash", .systemRed), destructive: true) {
                        noteField.text = ""
                    },
                ]))
            var associationRows: [SettingsRow] = [
                .info(CWL("关联机型"), associated.map { self.photoModelDisplayTitle($0) } ?? CWL("未关联"),
                      icon: ("shippingbox", .systemGray)),
            ]
            let currentOutputIsBLE = self.isNiuBluetoothOutputActive
            if currentOutputIsBLE && associated?.rawValue != model.rawValue {
                associationRows.append(.action(CWL("关联当前车型"), icon: ("link", .systemBlue),
                                               detail: { self.photoModelDisplayTitle(model) }) { [weak self] in
                    guard NiuBLEPresetMetadata.setAssociatedModel(model.rawValue, for: item.digest) else { return }
                    self?.reloadTopSettingsPage()
                })
            }
            if associated != nil {
                associationRows.append(.action(CWL("解除关联"), icon: ("xmark.circle", .systemRed),
                                               destructive: true) { [weak self] in
                    guard NiuBLEPresetMetadata.setAssociatedModel(nil, for: item.digest) else { return }
                    self?.reloadTopSettingsPage()
                })
            }
            sections.append(SettingsSection(
                CWL("设备关联"),
                footer: currentOutputIsBLE
                    ? CWL("关联仅用于在「车型预设」选择车型时提示该设备，不会切换当前车型或创建自定义车型；车型只在「车型预设」修改。")
                    : CWL("当前为 Wi-Fi 投屏，设备关联仅用于「小牛蓝牙投屏」车型，不会关联当前 Wi-Fi 车型；关联仅在「车型预设」选择小牛蓝牙投屏车型时提示该设备。"),
                associationRows))
            sections.append(SettingsSection([
                .action(CWL("保存修改"), icon: ("checkmark.circle.fill", .systemGreen)) { [weak self] in
                    guard let self else { return }
                    let trimmed = (nameField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    let nextName = trimmed.isEmpty ? item.name : String(trimmed.prefix(60))
                    if nextName != item.name {
                        NiuBLEPreset(name: nextName, digest: item.digest).save(select: false)
                    }
                    NiuBLEPresetMetadata.setNote(noteField.text, for: item.digest)
                    self.presetsChanged()
                    self.navigationController?.popViewController(animated: true)
                },
            ]))
            return sections
        }
        navigationController?.pushViewController(controller, animated: true)
    }

    private func reloadTopSettingsPage() {
        (navigationController?.topViewController as? SettingsPageController)?.reload()
    }

    private func refreshPresetManagementList() {
        clear(presetList)
        clear(vehicleBoundList)
        let selected = NiuBLEPreset.selected
        let items = NiuBLEPreset.all
        let vehicle = presetVehicleIdentity()
        let summaries = NiuPresetTargetPolicy.sortedSaved(
            items.map { NiuPresetSummary(name: $0.name, digest: $0.digest) },
            vehicle: vehicle?.identity)
        let rows = UIStackView()
        rows.axis = .vertical
        rows.spacing = 8
        let bound = vehicle?.identity.boundPeerDigest
        // The account-bound dashboard is not a saved preset. Keep it in its own section
        // so deleting a saved preset removes it from "Saved" instead of leaving an
        // undeletable row that looks like the same device.
        if let vehicle, let bound,
           NiuBluetoothPresetListPolicy.showsUnsavedBoundVehicle(
               boundDigest: bound, savedDigests: items.map(\.digest)) {
            let tags = presetCapabilityTags(vehicle.identity, summary: vehicle.summary)
            let statusNote = CWL("当前车辆 · 已验证 · 未保存") + (tags.isEmpty ? "" : "\n" + tags)
            let row = savedPresetRowView(
                name: vehicle.summary.label,
                digest: bound,
                active: selected?.digest == bound,
                boundConflict: false,
                associatedModel: nil,
                note: nil,
                statusNote: statusNote,
                onTap: { [weak self] in
                    self?.promptSaveBoundBluetoothPreset(name: vehicle.summary.label, digest: bound)
                }
            )
            vehicleBoundList.addArrangedSubview(row)
        }
        vehicleBoundSection?.isHidden = vehicleBoundList.arrangedSubviews.isEmpty
        if items.isEmpty {
            rows.addArrangedSubview(makePlaceholder(CWL("暂无已保存的蓝牙设备。")))
        } else {
            for summary in summaries {
                guard let item = items.first(where: { $0.digest == summary.digest }) else { continue }
                let active = selected?.digest == item.digest
                let boundConflict = NiuPresetTargetPolicy.isBoundConflict(
                    digest: item.digest, vehicle: vehicle?.identity)
                let row = savedPresetRowView(
                    name: item.name,
                    digest: item.digest,
                    active: active,
                    boundConflict: boundConflict,
                    associatedModel: item.associatedModel,
                    note: NiuBLEPresetMetadata.note(for: item.digest),
                    onTap: { [weak self] in
                        guard let self, !active else { return }
                        self.activateSavedBluetoothPreset(item, boundConflict: boundConflict)
                    },
                    onEdit: { [weak self] in
                        self?.editBluetoothNote(item)
                    },
                    onDelete: { [weak self] in
                        self?.confirmDeleteBluetoothPreset(item)
                    }
                )
                rows.addArrangedSubview(row)
            }
            rows.addArrangedSubview(savedPresetHintLabel())
        }
        savedPresetSection?.isHidden = false
        presetList.addArrangedSubview(rows)
    }

    private func presetsChanged() {
        if liveReconnectActive, let digest = liveReconnectBoundDigest,
           NiuBLEPreset.selected?.digest != digest {
            abortLiveReconnect(CWL("蓝牙预设已切换，已停止自动重连，请手动重试。"))
        }
        refreshPresets()
        if !discoveredOrder.isEmpty { rebuildDevices() }
        onPresetChange?()
    }

    private let scrollView = UIScrollView()
    private let stack = UIStackView()
    private let statusLabel = UILabel()
    private let noticeLabel = UILabel()
    private let scanButton = UIButton(type: .system)
    private let disconnectButton = UIButton(type: .system)
    private let preferSummarySwitch = UISwitch()
    private let devicesStack = UIStackView()
    private let servicesStack = UIStackView()
    private let characteristicsStack = UIStackView()
    private let radioDetailsLabel = UILabel()
    private let niuSummaryLabel = UILabel()
    private let previewStack = UIStackView()
    private let loopbackButton = UIButton(type: .system)
    private let loopbackStatusLabel = UILabel()
    private let localDashboardStatusLabel = UILabel()
    private let localDashboardGuidanceLabel = UILabel()
    private let localCapabilityControl = UISegmentedControl(items: NiuLocalCapability.allCases.map { $0.title })
    private let rememberDashboardButton = UIButton(type: .system)
    private let forgetDashboardButton = UIButton(type: .system)
    private let notificationStatusLabel = UILabel()
    private let notificationButton = UIButton(type: .system)
    private let notificationTestStatusLabel = UILabel()
    private let notificationTestButton = UIButton(type: .system)
    private let sampleWriteStatusLabel = UILabel()
    private let sampleWriteButton = UIButton(type: .system)
    private let logTextView = UITextView()
    private let logStatusLabel = UILabel()
    private let copyLogButton = UIButton(type: .system)
    private let clearLogButton = UIButton(type: .system)
    private let exportLogButton = UIButton(type: .system)

    private var central: CBCentralManager?
    private var scanWorkItem: DispatchWorkItem?
    private var connectWorkItem: DispatchWorkItem?
    private var discoveryWorkItem: DispatchWorkItem?
    private var characteristicWorkItem: DispatchWorkItem?
    private var backgroundObserver: NSObjectProtocol?
    private var protectedDataObserver: NSObjectProtocol?
    private var pendingScanRequest = false
    private var isScanning = false
    private var isDisposed = false
    private var connectionEpoch = 0

    private var discoveredOrder: [UUID] = []
    private var discoveredPeripherals: [UUID: CBPeripheral] = [:]
    private var discoveredNames: [UUID: String] = [:]
    private var discoveredRSSI: [UUID: Int] = [:]

    private var connectingPeripheral: CBPeripheral?
    private var connectedPeripheral: CBPeripheral?
    private var selectedService: CBService?
    private var characteristics: [CBCharacteristic] = []
    private var niuMatch: NiuBluetoothServiceMatch?
    private var characteristicPairStatus: NiuBluetoothCharacteristicPairStatus = .notChecked
    private var inferredProtocolVersion: Int?
    private var controllerPhase: NiuBLEControllerPhase = .idle
    private var settings = NiuBluetoothSettings.load()
    private var activeScanDeviceLimit = NiuBluetoothSettings().maximumDevices
    private var previewFirstJPEGData: Data?
    private var previewGeneration = 0
    private var isLoopbackRunning = false
    private var localProfile = NiuLocalDashboardProfile.load()
    private var pendingLocalCapability: NiuLocalCapability = .unknown
    private var connectedDeviceHash: String?

    private var roleResolution: NiuBLECharacteristicRoleResolution = .notChecked
    private var notifyCharacteristic: CBCharacteristic?
    private var transmitCharacteristic: CBCharacteristic?
    private var fxProTicketCharacteristic: CBCharacteristic?
    private var fxProTicketTracker = NiuFXProTicketReadTracker()
    private var fxProTicketTimeoutWorkItem: DispatchWorkItem?
    private var fxProTicketReadWorkItem: DispatchWorkItem?
    private var fxProDiscoveryActive = false
    private var loggedFXProWriteMode = false
    private var fxProDiscoveryPendingServices: Set<ObjectIdentifier> = []
    private var fxProDiscoveredByService: [ObjectIdentifier: [CBCharacteristic]] = [:]
    private var phoneHotspotDiscoveryModel: NiuModelIdentity?
    private var phoneHotspotDiscoveryPreset: NiuPreset?
    private var phoneHotspotDiscoveryMode: NiuWifiLinkMode?
    private weak var pageProjectionSource: NiuWiFiProjectionInfoSource?
    /// Optional frame sampling hook for the continuous navigation test page.
    /// The owning receiver sets it only for a running, displayed local video.
    var currentProjectionFrameProvider: (() -> CVPixelBuffer?)?
    /// Local route state source for the Bluetooth map "使用小牛导航提示" switch.
    var currentBLENavigationPromptProvider: (() -> NiuBLENavigationPrompt?)?
    var currentProjectionAvailabilityNote: String?
    private weak var continuousNavigationPage: NiuContinuousNavigationTestViewController?
    private var notificationPhase: NiuBLENotificationPhase = .off
    private var notificationPacketCount = 0
    private var notificationByteCount = 0
    private var notificationWorkItem: DispatchWorkItem?
    private var notificationRequestGeneration = 0
    private var notificationEpoch = 0
    private var notificationListeningMarker: (epoch: Int, uptime: TimeInterval)?

    private var navigationProvider: NiuBLEAuthorizedNavigationProvider?
    private var navigationProviderEpoch: Int?
    private var navigationChannel: NiuBLECoreBluetoothNavigationChannel?
    private var navigationTransport: NiuBLEProjectionNavigationTransport?
    private var kqiAuth: NiuKqiAuthSession?
    private var kqiAuthCompletion: ((NiuKqiAuthResult) -> Void)?
    private var kqiAuthTimeout: Timer?
    private var kqiAuthRun: KqiAuthRun?
    private var kqiAuthRunSequence: UInt64 = 0
    private var kqiAuthWriteSerial: UInt64 = 0
    private var kqiAuthPendingWrite: DispatchWorkItem?

    private struct KqiAuthRun {
        let token: UInt64
        let connectionEpoch: Int
        let accountProtocolVersion: Int
        let measuredProtocolVersion: Int?
        let authProtocolVersion: Int
        let binding: NiuKqiAuthLogBinding
        let pacingApplies: Bool
        let notificationListeningAt: TimeInterval?
        let vaultCredentialMac: String?
        let wheelCredentialRevision: UInt64?
        var phase: NiuKqiAuthLogPhase
        var firstFrameSentAt: TimeInterval?
        var lastWriteAt: TimeInterval?
        var lastReplyAt: TimeInterval?
        var lastReplyKind: NiuKqiAuthLogReplyKind?
        var subscriptionToFirstFrameMilliseconds: Int?
        var writeToReplyMilliseconds: Int?
        var replyToSecondFrameMilliseconds: Int?
        var isPacing: Bool
    }
    private var instructionPending: ((NiuInstructionResult) -> Void)?
    private var instructionTimer: Timer?
    private weak var liveCredentialButton: UIButton?
    private var navigationGeneration: UInt32 = 0

    /// RX observation window for 仪表通知配置测试. It never writes.
    private static let notificationObservationSeconds: TimeInterval = 3
    /// Sample write test pacing: tick the sender while waiting for verified ACKs.
    private static let sampleWriteTickSeconds: TimeInterval = 0.5
    /// The write test only ever sends this one small, locally rendered sample.
    private static let sampleNavigationWidth = 345
    private static let sampleNavigationHeight = 255
    private static let sampleJPEGMaximumQuality = 50
    /// Conservative local test cap; it is not a claim about dashboard limits.
    private static let sampleMaximumBytes = 32 * 1024

    private enum NotificationTestPhase: Equatable {
        case idle
        case subscribing
        case observing
        case stopping
    }

    private enum NotificationTestOutcome: Equatable {
        case succeeded
        case failed
        case timedOut
        case cancelled
        case unavailable

        var logState: NiuBLEDiagnosticLog.TestState {
            switch self {
            case .succeeded: return .succeeded
            case .failed, .timedOut: return .failed
            case .cancelled: return .cancelled
            case .unavailable: return .unavailable
            }
        }
    }

    private var notificationTestPhase: NotificationTestPhase = .idle
    private var notificationTestWorkItem: DispatchWorkItem?
    private var notificationTestObservedPackets = 0
    private var notificationTestObservedBytes = 0
    private var notificationRequestedAt: Date?

    private var sampleWriteSender: NiuBLEProjectionSender?
    private var sampleWriteTimer: DispatchWorkItem?
    private var sampleWriteRequestGeneration = 0
    private var sampleWriteStartedAt: Date?
    private var sampleWriteChunkCount = 0
    private var sampleWriteByteCount = 0

    // MARK: - Adaptive image profile, magic wheel and navigation tests
    // Everything here stays local unless an explicitly injected authorized
    // adapter is ready; no default provider exists in this app.

    var windPhotoEnabled = false
    /// 来源为独立投屏（地图/仪表）时，连续发送读取独立帧而不是 CarPlay 本地画面。
    var usesIndependentProjectionSource = false
    private let livePhotoButton = UIButton(type: .system)
    private var photoAutoStart = NiuBLEPhotoAutoStart()
    private var livePhotoID: UUID?
    private weak var photoSource: NiuBLEAuthorizedNavigationProvider?
    private var lastPhoto: Data?
    private var lastHdQuality: Int?
    private var lastCapture: TimeInterval = 0
    private var imageProfile = NiuAdaptiveNavigationImageProfile.load()
    private var preparedImage: NiuBLEPreparedNavigationImage?
    private enum TestCard: String, CaseIterable {
        case brand = "carwithin_test_brand"
        case route = "carwithin_test_route"
        case rgb = "carwithin_test_rgb"

        var title: String {
            switch self {
            case .brand: return CWL("品牌图")
            case .route: return CWL("模拟导航")
            case .rgb: return CWL("RGB 三色")
            }
        }
    }

    private lazy var testCardPicker = UISegmentedControl(items: TestCard.allCases.map(\.title))
    private var testImageNote: String?
    private var imagePreview: UIImage?
    private let imagePickerButton = UIButton(type: .system)
    private let imageContinuousButton = UIButton(type: .system)
    private let imageLoopbackButton = UIButton(type: .system)
    private let imageSendButton = UIButton(type: .system)
    private let imageStopButton = UIButton(type: .system)
    private let imageStatusLabel = UILabel()
    private let imagePreviewView = UIImageView()
    private var imagePreparationID: UUID?
    private var imageTransferTimer: DispatchWorkItem?
    private var imageTransferGeneration = 0
    private var bleNavigationPromptTimer: Timer?
    private var bleNavigationPromptSending = false
    private var bleNavigationPromptPendingFrames: [Data] = []
    private var bleNavigationPromptPendingIndex = 0
    private var bleNavigationPromptPendingToken: UInt64 = 0
    private var bleNavigationPromptLastSentAt: TimeInterval = 0
    private var bleNavigationPromptLastClearAt: TimeInterval = 0
    private var bleNavigationPromptWasActive = false
    private var v21SlowSession = NiuBLEV21SlowPhotoSession()
    private var v21SlowFirstPhotoWork: DispatchWorkItem?
    private var v21SlowFirstPhotoPending = false
    private var v21SlowFirstPhotoToken = 0
    private var isLocalLoopbackRunning = false
    private var preparedImageCount = 0
    private var liveAdaptive = NiuBLEAdaptiveTransfer(upperQuality: NiuPhotoField.next.read(),
                                                      upperBytes: NiuPhotoField.limit.read())
    private var liveStats = NiuBLETransferStats()
    private var liveTransferStartedAt: TimeInterval = 0
    private var liveAutoReconnect = NiuBLEAutoReconnect()
    private var liveReconnectBoundPeer: UUID?
    private var liveReconnectBoundDigest: String?
    private var liveReconnectBoundModel: NiuPhotoModel?
    private var liveCompatibilityModel: NiuPhotoModel?

    private struct ActiveTransportSelection {
        let profile: NiuBLETransportProfile
        let resolution: NiuBLETransportResolution
        let effective: NiuBLETransportStrategy
        let usesSavedProfile: Bool
    }

    private struct LiveTransportSession {
        let deviceDigest: String?
        let peerIdentifier: UUID?
        let model: NiuPhotoModel
        let protocolVersion: Int
        let profile: NiuBLETransportProfile
        let resolution: NiuBLETransportResolution
    }

    private var liveTransportSession: LiveTransportSession?
    private var liveAutoSwitchConsumed = false
    private var liveAutoSwitchOverrideStrategy: NiuBLETransportStrategy?
    private var liveAutoSwitchOverrideProtocol: Int?
    private var lastFrameWasStatic = false
    private var versionMismatchPromptKey: String?
    private var versionMismatchPromptPresented = false
    private var versionMismatchRejectedKey: String?
    private var pendingVersionMismatchContinuation: (() -> Void)?
    private weak var versionMismatchAlert: UIAlertController?
    private var selectionVersionMismatchPromptPresented = false
    private weak var selectionVersionMismatchAlert: UIAlertController?

    private func storedTransportProfile(for digest: String?,
                                        model: NiuPhotoModel,
                                        protocolVersion: Int) -> NiuBLETransportProfile? {
        NiuBLETransportProfileStore().effectiveProfile(for: digest,
                                                       model: model,
                                                       protocolVersion: protocolVersion)
    }

    private func activeCustomBLEStrategy(for protocolVersion: Int,
                                         model: NiuPhotoModel = NiuPhotoModel.current) -> NiuBLETransportStrategy? {
        NiuBLECustomPresetStore.active(for: model)?.strategy(for: protocolVersion)
    }

    private func resolveTransport(_ profile: NiuBLETransportProfile?,
                                  model: NiuPhotoModel,
                                  liveProtocolVersion: Int) -> NiuBLETransportResolution {
        NiuBLETransportStrategyResolver.resolve(
            profile: profile,
            model: model,
            liveProtocolVersion: liveProtocolVersion,
            customStrategy: activeCustomBLEStrategy(for: liveProtocolVersion, model: model))
    }

    private func freshTransportSelection() -> ActiveTransportSelection? {
        guard let provider = navigationProvider,
              isNavigationProviderLive(provider),
              [20, 21].contains(provider.protocolVersion) else { return nil }
        let model = NiuPhotoModel.current
        let stored = storedTransportProfile(for: connectedDeviceHash,
                                            model: model,
                                            protocolVersion: provider.protocolVersion)
        let resolution = resolveTransport(stored,
                                          model: model,
                                          liveProtocolVersion: provider.protocolVersion)
        return ActiveTransportSelection(profile: resolution.profile,
                                        resolution: resolution,
                                        effective: resolution.effective,
                                        usesSavedProfile: resolution.usesSavedProfile)
    }

    private func activeTransportSelection() -> ActiveTransportSelection? {
        guard let provider = navigationProvider,
              isNavigationProviderLive(provider),
              [20, 21].contains(provider.protocolVersion) else { return nil }
        let model = NiuPhotoModel.current
        let live = provider.protocolVersion
        guard let session = liveTransportSession,
              session.protocolVersion == live,
              session.model == model,
              session.deviceDigest == connectedDeviceHash else {
            return freshTransportSelection()
        }
        let overrideStrategy: NiuBLETransportStrategy? = {
            guard session.resolution.requested == .automatic,
                  let override = liveAutoSwitchOverrideStrategy,
                  override != .automatic,
                  liveAutoSwitchOverrideProtocol == live else { return nil }
            return override
        }()
        return ActiveTransportSelection(profile: session.profile,
                                        resolution: session.resolution,
                                        effective: overrideStrategy ?? session.resolution.effective,
                                        usesSavedProfile: session.resolution.usesSavedProfile)
    }

    private func effectiveImageProfile(_ base: NiuAdaptiveNavigationImageProfile,
                                       selection: ActiveTransportSelection?) -> NiuAdaptiveNavigationImageProfile {
        guard let selection else { return base }
        return selection.profile.applying(to: base, effectiveStrategy: selection.effective)
    }

    private func applyV21NavigationLifecycle(for profile: NiuBLETransportProfile,
                                             provider: NiuBLEAuthorizedNavigationProvider? = nil) {
        let current = provider ?? navigationProvider
        let enabled = current?.protocolVersion == 21 && profile.v21AutoNavigationLifecycle
        (current as? NiuBLEAuthorizedNavigationModuleProvider)?.setV21NavigationAutoEnabled(enabled)
    }

    private func armLiveTransportSession() {
        guard let provider = navigationProvider,
              isNavigationProviderLive(provider),
              [20, 21].contains(provider.protocolVersion) else {
            liveTransportSession = nil
            (navigationProvider as? NiuBLEAuthorizedNavigationModuleProvider)?
                .setV21NavigationAutoEnabled(false)
            return
        }
        let model = NiuPhotoModel.current
        let live = provider.protocolVersion
        let stored = storedTransportProfile(for: connectedDeviceHash,
                                            model: model,
                                            protocolVersion: live)
        let resolution = resolveTransport(stored,
                                          model: model,
                                          liveProtocolVersion: live)
        if liveAutoSwitchOverrideProtocol != live {
            liveAutoSwitchOverrideStrategy = nil
            liveAutoSwitchOverrideProtocol = nil
        }
        liveTransportSession = LiveTransportSession(deviceDigest: connectedDeviceHash,
                                                    peerIdentifier: connectedPeripheral?.identifier,
                                                    model: model,
                                                    protocolVersion: live,
                                                    profile: resolution.profile,
                                                    resolution: resolution)
        applyV21NavigationLifecycle(for: resolution.profile, provider: provider)
    }

    private func resetLiveTransportSession(clearAutoSwitch: Bool) {
        liveTransportSession = nil
        lastFrameWasStatic = false
        if clearAutoSwitch {
            liveAutoSwitchConsumed = false
            liveAutoSwitchOverrideStrategy = nil
            liveAutoSwitchOverrideProtocol = nil
        }
    }

    // MARK: - Selected vs. measured Bluetooth version confirmation

    private func hasPresentedControllerInChain() -> Bool {
        var current: UIViewController? = self
        while let controller = current {
            if controller.presentedViewController != nil { return true }
            current = controller.parent
        }
        return false
    }

    private func allowVersionMismatchPromptOnExplicitRetry() {
        versionMismatchRejectedKey = nil
    }

    private func currentVersionMismatchForConnectedVehicle() -> NiuBLEVersionMismatch? {
        guard presentationMode == .projectionExperiment || presentationMode == .singleImageTest else { return nil }
        guard let peer = connectedPeripheral, peer.state == .connected,
              let digest = connectedDeviceHash,
              NiuBLEPreset.selected?.digest == digest,
              liveSessionController.state.isAuthorized,
              liveSessionBindingMatches(),
              let context = liveSessionController.context,
              context.peerIdentifier == peer.identifier,
              let live = inferredProtocolVersion ?? niuMatch?.protocolVersion,
              [20, 21].contains(live),
              context.protocolVersion == live,
              niuMatch?.protocolVersion == live else { return nil }
        let usesLivePhotoProof: Bool = {
            guard presentationMode == .projectionExperiment, !singleFrame,
                  livePhotoID != nil,
                  let provider = navigationProvider,
                  photoSource === provider,
                  (provider as AnyObject) === liveAttachedNavigationSource,
                  isNavigationProviderLive(provider),
                  let auth = liveSessionController.session?.authorizationProvider as? NiuKqiAuthorizationProvider
            else { return false }
            return auth.hasLivePhotoContinuityProof(
                livePhotoID: livePhotoID,
                binding: context,
                protectedDataAvailable: UIApplication.shared.isProtectedDataAvailable)
        }()
        if usesLivePhotoProof {
            // The verified live-photo stamp already proved exact peer binding and
            // current credentials without a Keychain read on every frame.
            guard NiuLocalDashboardProfile.hashIdentifier(peer.identifier.uuidString) == digest else { return nil }
        } else {
            guard let vehicle = NiuKqiCredentialVault.shared.selectedVehicle(), !vehicle.isEmpty,
                  NiuKqiCredentialVault.shared.current(for: peer.identifier) != nil else { return nil }
            let bound = NiuKqiCredentialVault.shared.boundPeerDigest()
            if let bound, !bound.isEmpty, bound != digest { return nil }
        }
        let model = NiuPhotoModel.current
        let custom = NiuBLECustomPresetStore.active(for: model)
        return NiuBLEVersionSwitchPolicy.mismatch(model: model, custom: custom,
                                                  measuredVersion: live,
                                                  isCurrentVehicleSession: true)
    }

    // MARK: - Selection-time confirmation (live GATT, no authorization required)

    private struct SelectionVersionMismatchCandidate {
        let mismatch: NiuBLEVersionMismatch
        let customPreset: NiuBLECustomPreset?
        let epoch: Int
        let peer: UUID
        let digest: String
        let vehicle: String
    }

    /// Called immediately after applying a built-in or custom Bluetooth photo
    /// model selection. Only a live connected dashboard's GATT measurement is used.
    static func presentModelSelectionVersionMismatchIfNeeded(from presenter: UIViewController,
                                                              attempt: Int = 0) {
        if !Thread.isMainThread {
            DispatchQueue.main.async {
                presentModelSelectionVersionMismatchIfNeeded(from: presenter, attempt: attempt)
            }
            return
        }
        guard UIApplication.shared.applicationState == .active,
              let controller = activeControllers.allObjects.first(where: {
                  !$0.isDisposed && $0.selectionVersionMismatchCandidate() != nil
              }) else { return }
        guard presenter.viewIfLoaded?.window != nil else {
            retryModelSelectionVersionMismatchPresentation(from: presenter, attempt: attempt)
            return
        }
        guard presenter.presentedViewController == nil, !presenter.isBeingDismissed else {
            retryModelSelectionVersionMismatchPresentation(from: presenter, attempt: attempt)
            return
        }
        _ = controller.presentSelectionVersionMismatchPrompt(from: presenter)
    }

    private static func retryModelSelectionVersionMismatchPresentation(from presenter: UIViewController,
                                                                       attempt: Int) {
        guard attempt < 12 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            presentModelSelectionVersionMismatchIfNeeded(from: presenter, attempt: attempt + 1)
        }
    }

    private func selectionVersionMismatchCandidate() -> SelectionVersionMismatchCandidate? {
        guard !isDisposed,
              let peer = connectedPeripheral, peer.state == .connected,
              let digest = connectedDeviceHash,
              let vehicle = NiuKqiCredentialVault.shared.selectedVehicle(), !vehicle.isEmpty,
              NiuBLEPreset.selected?.digest == digest,
              NiuKqiCredentialVault.shared.current(for: peer.identifier) != nil,
              let match = niuMatch,
              let inferred = inferredProtocolVersion,
              match.protocolVersion == inferred,
              [20, 21].contains(inferred) else { return nil }
        let bound = NiuKqiCredentialVault.shared.boundPeerDigest()
        if let bound, !bound.isEmpty, bound != digest { return nil }
        let model = NiuPhotoModel.current
        let custom = NiuBLECustomPresetStore.active(for: model)
        guard let mismatch = NiuBLEVersionSwitchPolicy.mismatch(
            model: model, custom: custom, measuredVersion: inferred, isCurrentVehicleSession: true
        ) else { return nil }
        return SelectionVersionMismatchCandidate(mismatch: mismatch, customPreset: custom,
                                                 epoch: connectionEpoch, peer: peer.identifier,
                                                 digest: digest, vehicle: vehicle)
    }

    private func presentSelectionVersionMismatchPrompt(from presenter: UIViewController) -> Bool {
        guard !isDisposed,
              !versionMismatchPromptPresented,
              !selectionVersionMismatchPromptPresented,
              UIApplication.shared.applicationState == .active,
              presenter.viewIfLoaded?.window != nil,
              presenter.presentedViewController == nil,
              let candidate = selectionVersionMismatchCandidate() else { return false }
        selectionVersionMismatchPromptPresented = true
        let alert = UIAlertController(
            title: NiuBLEVersionSwitchPolicy.promptTitle,
            message: NiuBLEVersionSwitchPolicy.confirmationMessage(
                selectedVersion: candidate.mismatch.selectedVersion,
                measuredVersion: candidate.mismatch.measuredVersion),
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: NiuBLEVersionSwitchPolicy.rejectButtonTitle, style: .cancel) { [weak self, weak alert] _ in
            guard let self else { return }
            if self.selectionVersionMismatchAlert === alert { self.selectionVersionMismatchAlert = nil }
            self.selectionVersionMismatchPromptPresented = false
            self.appendDiagnosticLog(.photoStage("蓝牙版本不一致 · 选择车型 · 已保持当前选项，保留刚选配置"))
        })
        alert.addAction(UIAlertAction(title: NiuBLEVersionSwitchPolicy.confirmButtonTitle(
            measuredVersion: candidate.mismatch.measuredVersion), style: .default) { [weak self, weak alert] _ in
            guard let self else { return }
            if self.selectionVersionMismatchAlert === alert { self.selectionVersionMismatchAlert = nil }
            self.selectionVersionMismatchPromptPresented = false
            self.confirmSelectionVersionMismatch(candidate)
        })
        selectionVersionMismatchAlert = alert
        appendDiagnosticLog(.photoStage("蓝牙版本不一致 · 选择车型 · 所选 v\(candidate.mismatch.selectedVersion) · 实测 v\(candidate.mismatch.measuredVersion) · 等待用户确认"))
        presenter.present(alert, animated: true) { [weak self, weak alert] in
            guard let self, let alert, self.selectionVersionMismatchAlert === alert else { return }
            if presenter.presentedViewController !== alert {
                self.cancelSelectionVersionMismatchPrompt()
            }
        }
        return true
    }

    private func confirmSelectionVersionMismatch(_ candidate: SelectionVersionMismatchCandidate) {
        let live = candidate.mismatch.measuredVersion
        guard UIApplication.shared.applicationState == .active else {
            appendDiagnosticLog(.photoStage("蓝牙版本确认未写入 · 应用不在前台"))
            return
        }
        let stillSame: Bool = {
            guard !isDisposed,
                  connectionEpoch == candidate.epoch,
                  NiuKqiCredentialVault.shared.selectedVehicle() == candidate.vehicle,
                  let currentPeer = connectedPeripheral,
                  currentPeer.identifier == candidate.peer,
                  currentPeer.state == .connected,
                  connectedDeviceHash == candidate.digest,
                  NiuBLEPreset.selected?.digest == candidate.digest,
                  NiuKqiCredentialVault.shared.current(for: candidate.peer) != nil,
                  inferredProtocolVersion == live,
                  niuMatch?.protocolVersion == live else { return false }
            let bound = NiuKqiCredentialVault.shared.boundPeerDigest()
            guard bound == nil || bound?.isEmpty == true || bound == candidate.digest else { return false }
            let currentModel = NiuPhotoModel.current
            let currentCustom = NiuBLECustomPresetStore.active(for: currentModel)
            return NiuBLEVersionSwitchPolicy.selectionStillMatches(
                expectedMismatch: candidate.mismatch,
                expectedCustom: candidate.customPreset,
                currentModel: currentModel,
                currentCustom: currentCustom,
                currentMeasuredVersion: inferredProtocolVersion)
        }()
        guard stillSame else {
            appendDiagnosticLog(.photoStage("蓝牙版本确认未写入 · 连接、车辆、设备或所选版本已在确认时变化"))
            return
        }
        guard let adopted = NiuBLECustomPresetStore.adoptMeasuredProtocolVersion(
            live, for: candidate.mismatch.model
        ) else {
            appendDiagnosticLog(.photoStage("蓝牙版本确认写入失败 · 未更改原配置"))
            return
        }
        resetLiveTransportSession(clearAutoSwitch: true)
        armLiveTransportSession()
        onPresetChange?()
        onProjectionChange?()
        let originNote = candidate.mismatch.isCustomPreset ? CWL("原自定义车型") : CWL("原内置车型")
        appendDiagnosticLog(.photoStage("蓝牙版本确认切换 · 选择车型 · 所选 v\(candidate.mismatch.selectedVersion) → 实测 v\(live) · 策略 自动 · \(originNote) \(candidate.mismatch.model.title) · \(adopted.displayName)"))
    }

    private func versionMismatchKey(_ mismatch: NiuBLEVersionMismatch) -> String {
        "\(connectionEpoch)|\(connectedPeripheral?.identifier.uuidString ?? "")|\(connectedDeviceHash ?? "")|\(mismatch.model.rawValue)|\(mismatch.isCustomPreset ? "custom" : "builtin")|\(mismatch.selectedVersion)|\(mismatch.measuredVersion)"
    }

    private func stopVersionMismatchSendUnableToPresent(_ mismatch: NiuBLEVersionMismatch) {
        let message = CWL("所选蓝牙 {1} 与仪表实测蓝牙 {2} 不一致，当前无法显示确认；本次发送已停止，请回到前台后重新启动。",
                          [String(mismatch.selectedVersion), String(mismatch.measuredVersion)])
        stopImageTransfer()
        imageStatusLabel.text = message
        appendDiagnosticLog(.photoStage("蓝牙版本不一致 · 当前不在前台或无法显示确认 · 本次发送已停止，未自动同意"))
        updateImageTransferControls(preserveStatus: true)
    }

    private func pauseImageProjectionForVersionMismatch() {
        photoAutoStart.cancel()
        resetV21SlowPhotoSession()
        imageTransferGeneration += 1
        imageTransferTimer?.cancel()
        imageTransferTimer = nil
        if imagePreparationID != nil {
            imagePreparationID = nil
            (navigationProvider as? NiuBLEAuthorizedNavigationModuleProvider)?.cancelPhotoPreparation()
        }
        pendingOutputJPEG = nil
        if authorizedIntegration.isTransferActive { authorizedIntegration.stop() }
        authorizedIntegration.endCompatibilitySession(reason: CWL("蓝牙版本不一致，等待确认"))
        imageStatusLabel.text = CWL("所选蓝牙版本与仪表实测不一致，已暂停本次蓝牙图片投屏，等待确认。")
        updateImageTransferControls(preserveStatus: true)
    }

    private func cancelSelectionVersionMismatchPrompt() {
        selectionVersionMismatchPromptPresented = false
        if let alert = selectionVersionMismatchAlert,
           alert.presentingViewController != nil {
            alert.dismiss(animated: false)
        }
        selectionVersionMismatchAlert = nil
    }

    private func cancelVersionMismatchPrompt() {
        pendingVersionMismatchContinuation = nil
        versionMismatchPromptPresented = false
        versionMismatchPromptKey = nil
        if let alert = versionMismatchAlert,
           alert.presentingViewController != nil {
            alert.dismiss(animated: false)
        }
        versionMismatchAlert = nil
        cancelSelectionVersionMismatchPrompt()
    }

    private func rejectVersionMismatchPrompt(_ mismatch: NiuBLEVersionMismatch, key: String) {
        versionMismatchRejectedKey = key
        versionMismatchPromptPresented = false
        versionMismatchPromptKey = nil
        pendingVersionMismatchContinuation = nil
        stopImageTransfer()
        let message = CWL("已保持当前选项：所选蓝牙 {1} 与仪表实测蓝牙 {2} 不一致，本次发送已停止，原配置未更改。",
                          [String(mismatch.selectedVersion), String(mismatch.measuredVersion)])
        imageStatusLabel.text = message
        appendDiagnosticLog(.photoStage(message))
        updateImageTransferControls(preserveStatus: true)
    }

    private func confirmVersionMismatchPrompt(_ mismatch: NiuBLEVersionMismatch,
                                              key: String,
                                              epoch: Int,
                                              peer: UUID,
                                              digest: String,
                                              vehicle: String,
                                              resume: @escaping () -> Void) {
        guard UIApplication.shared.applicationState == .active else {
            versionMismatchRejectedKey = key
            versionMismatchPromptPresented = false
            versionMismatchPromptKey = nil
            pendingVersionMismatchContinuation = nil
            stopImageTransfer()
            imageStatusLabel.text = CWL("应用不在前台，未切换蓝牙版本，本次发送已停止；请重新启动。")
            appendDiagnosticLog(.photoStage("蓝牙版本确认未写入 · 应用不在前台"))
            updateImageTransferControls(preserveStatus: true)
            return
        }
        let live = mismatch.measuredVersion
        let stillSame: Bool = {
            guard !isDisposed,
                  connectionEpoch == epoch,
                  NiuKqiCredentialVault.shared.selectedVehicle() == vehicle,
                  let currentPeer = connectedPeripheral,
                  currentPeer.identifier == peer,
                  currentPeer.state == .connected,
                  connectedDeviceHash == digest,
                  NiuBLEPreset.selected?.digest == digest,
                  NiuKqiCredentialVault.shared.current(for: peer) != nil,
                  liveSessionController.state.isAuthorized,
                  liveSessionBindingMatches(),
                  let context = liveSessionController.context,
                  context.peerIdentifier == peer,
                  context.protocolVersion == live,
                  inferredProtocolVersion == live,
                  niuMatch?.protocolVersion == live,
                  notificationPhase == .listening,
                  NiuPhotoModel.current == mismatch.model else { return false }
            let bound = NiuKqiCredentialVault.shared.boundPeerDigest()
            guard bound == nil || bound?.isEmpty == true || bound == digest else { return false }
            let custom = NiuBLECustomPresetStore.active(for: mismatch.model)
            guard (custom != nil) == mismatch.isCustomPreset else { return false }
            return NiuBLEVersionSwitchPolicy.explicitlySelectedProtocolVersion(
                model: mismatch.model, custom: custom) == mismatch.selectedVersion
        }()
        versionMismatchPromptPresented = false
        versionMismatchPromptKey = nil
        pendingVersionMismatchContinuation = nil
        versionMismatchAlert = nil
        guard stillSame else {
            versionMismatchRejectedKey = key
            stopImageTransfer()
            imageStatusLabel.text = CWL("连接、车辆或设备已变化，未切换蓝牙版本；本次发送已停止，请重新启动。")
            appendDiagnosticLog(.photoStage("蓝牙版本确认未写入 · 连接、车辆、设备或所选版本已在确认时变化"))
            updateImageTransferControls(preserveStatus: true)
            return
        }
        guard let adopted = NiuBLECustomPresetStore.adoptMeasuredProtocolVersion(live, for: mismatch.model) else {
            versionMismatchRejectedKey = key
            stopImageTransfer()
            imageStatusLabel.text = CWL("未能写入蓝牙版本配置，本次发送已停止，原配置保持不变。")
            appendDiagnosticLog(.photoStage("蓝牙版本确认写入失败 · 未更改原配置"))
            updateImageTransferControls(preserveStatus: true)
            return
        }
        resetLiveTransportSession(clearAutoSwitch: true)
        armLiveTransportSession()
        onPresetChange?()
        onProjectionChange?()
        let originNote = mismatch.isCustomPreset ? CWL("原自定义车型") : CWL("原内置车型")
        appendDiagnosticLog(.photoStage("蓝牙版本确认切换 · 所选 v\(mismatch.selectedVersion) → 实测 v\(live) · 策略 自动 · \(originNote) \(mismatch.model.title) · \(adopted.displayName)"))
        let canContinue = !isDisposed &&
            connectionEpoch == epoch &&
            connectedPeripheral?.identifier == peer &&
            connectedPeripheral?.state == .connected &&
            connectedDeviceHash == digest &&
            liveSessionController.state.isAuthorized &&
            liveSessionBindingMatches() &&
            notificationPhase == .listening &&
            inferredProtocolVersion == live &&
            niuMatch?.protocolVersion == live &&
            UIApplication.shared.applicationState == .active &&
            viewIfLoaded?.window != nil
        guard canContinue else {
            stopImageTransfer()
            imageStatusLabel.text = CWL("已切换到蓝牙 {1} · 自动，但当前连接或投屏会话已变化，请重新启动投屏。", [String(live)])
            appendDiagnosticLog(.photoStage("蓝牙版本确认已写入 · 实连 v\(live) · 当前连接或会话已变化，未继续发送"))
            updateImageTransferControls(preserveStatus: true)
            return
        }
        imageStatusLabel.text = CWL("已按实测切换到蓝牙 {1} · 自动，将继续本次投屏。", [String(live)])
        updateImageTransferControls(preserveStatus: true)
        resume()
    }

    /// Returns true when sending must stay paused. Prompts only in the
    /// foreground for an explicitly selected 20/21 version that differs from the
    /// current vehicle session's live GATT measurement.
    private func guardVersionMismatchAllowsSending(_ resume: @escaping () -> Void) -> Bool {
        guard let mismatch = currentVersionMismatchForConnectedVehicle() else { return false }
        let key = versionMismatchKey(mismatch)
        if versionMismatchRejectedKey == key {
            stopImageTransfer()
            return true
        }
        if versionMismatchPromptPresented || selectionVersionMismatchPromptPresented {
            return true
        }
        pauseImageProjectionForVersionMismatch()
        guard UIApplication.shared.applicationState == .active,
              viewIfLoaded?.window != nil,
              !hasPresentedControllerInChain(),
              let peer = connectedPeripheral?.identifier,
              let digest = connectedDeviceHash,
              let vehicle = NiuKqiCredentialVault.shared.selectedVehicle(),
              !vehicle.isEmpty else {
            stopVersionMismatchSendUnableToPresent(mismatch)
            return true
        }
        let epoch = connectionEpoch
        versionMismatchPromptPresented = true
        versionMismatchPromptKey = key
        pendingVersionMismatchContinuation = resume
        let alert = UIAlertController(
            title: NiuBLEVersionSwitchPolicy.promptTitle,
            message: NiuBLEVersionSwitchPolicy.confirmationMessage(
                selectedVersion: mismatch.selectedVersion,
                measuredVersion: mismatch.measuredVersion),
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: NiuBLEVersionSwitchPolicy.rejectButtonTitle, style: .cancel) { [weak self] _ in
            guard let self else { return }
            self.versionMismatchAlert = nil
            self.rejectVersionMismatchPrompt(mismatch, key: key)
        })
        alert.addAction(UIAlertAction(title: NiuBLEVersionSwitchPolicy.confirmButtonTitle(
            measuredVersion: mismatch.measuredVersion), style: .default) { [weak self] _ in
            guard let self else { return }
            self.versionMismatchAlert = nil
            self.confirmVersionMismatchPrompt(mismatch, key: key, epoch: epoch, peer: peer,
                                              digest: digest, vehicle: vehicle, resume: resume)
        })
        versionMismatchAlert = alert
        appendDiagnosticLog(.photoStage("蓝牙版本不一致 · 所选 v\(mismatch.selectedVersion) · 实测 v\(mismatch.measuredVersion) · 等待用户确认（已暂停发送）"))
        present(alert, animated: true) { [weak self] in
            guard let self, self.versionMismatchPromptKey == key else { return }
            guard self.presentedViewController === self.versionMismatchAlert else {
                self.cancelVersionMismatchPrompt()
                self.stopVersionMismatchSendUnableToPresent(mismatch)
                return
            }
        }
        return true
    }

    private func checkCompatibilityModelStillSelected() {
        guard let bound = liveCompatibilityModel else { return }
        guard bound != NiuPhotoModel.current else { return }
        resetV21SlowPhotoSession()
        liveCompatibilityModel = nil
        authorizedIntegration.endCompatibilitySession(reason: CWL("车型配置已变化"))
        if livePhotoID != nil {
            endLivePhotos(CWL("车型配置已变化，已停止兼容发送。"))
        }
    }
    private var liveReconnectActive = false
    private var liveReconnectCleanupInProgress = false
    private var liveReconnectScheduledWork: DispatchWorkItem?
    private var liveReconnectWatchWork: DispatchWorkItem?
    private var liveReconnectNotificationRequested = false
    private var liveReconnectAuthRequested = false
    private var liveReconnectAttemptStartedAt: TimeInterval = 0
    private var liveReconnectSawConnecting = false

    private struct PhoneHotspotRecoveryBinding {
        let gateID: UUID
        let peer: UUID
        let digest: String
        let accountVehicle: String
        let model: NiuModelIdentity?
        let preset: NiuPreset
        let credentialMAC: String
        let credentialProtocolVersion: Int
        let protocolVersion: Int
        let connectionEpoch: Int
        let notificationEpoch: Int
        let generation: UInt32
        let adapterIdentity: ObjectIdentifier
        let coordinatorIdentity: ObjectIdentifier
        let deadline: TimeInterval
    }
    private var phoneHotspotRecovery = NiuPhoneHotspotRecovery()
    private var phoneHotspotRecoveryBinding: PhoneHotspotRecoveryBinding?
    private var phoneHotspotRecoveryScheduledWork: DispatchWorkItem?
    private var phoneHotspotRecoveryWatchWork: DispatchWorkItem?
    private var phoneHotspotRecoveryNotificationRequested = false
    private var phoneHotspotRecoveryAuthRequested = false
    private var phoneHotspotRecoveryAttemptStartedAt: TimeInterval = 0
    private var phoneHotspotRecoverySawConnecting = false
    private var phoneHotspotRecoveryCleanupInProgress = false
    /// Receiver binds this when its single phone-hotspot probe attempt starts.
    /// Invoked only after same-device re-subscribe + re-authorization + identity
    /// verification + read-only polling arming.
    var onPhoneHotspotPollingRecovered: ((NiuProjectionSessionCoordinator, NiuHotspotAdapter) -> Bool)?
    var phoneHotspotPollingRecoveryFailure: String? { phoneHotspotRecovery.lastFailure }

    /// Explicit V3/V4 version-table capability from the currently injected
    /// provider. It is consulted at send time only; a provider without it keeps
    /// the image path blocked instead of guessing a checksum or target.
    private var authorizedFileChecksumPolicy: NiuBLEFileChecksumPolicy? {
        (navigationProvider as? NiuBLEAuthorizedNavigationChecksumSource)?.fileChecksumPolicy
    }

    /// CarPlay knob sink for the same wheel direction handler; the owning
    /// receiver gates it to a running NIU output.
    var applyRecommendation: ((NiuProjectionRecommendation) -> Bool)?
    var onWheelDirection: ((NiuWheelDirection) -> Void)?
    /// NIU output menu id used by the existing 车把按键 page for this session
    /// (63 for instrument Wi-Fi, 203 for Bluetooth image projection).
    var wheelOutputIdentifier = NiuWheelSettings.niuOutputIdentifier

    private lazy var authorizedIntegration: NiuBLEAuthorizedIntegration = {
        let integration = NiuBLEAuthorizedIntegration(
            wheelRouter: NiuWheelRouter(settings: self.loadWheelSettings(output: self.wheelOutputIdentifier)),
            transportProvider: { [weak self] in self?.liveAuthorizedTransport() },
            directionSink: { [weak self] direction in self?.onWheelDirection?(direction) })
        integration.authorizationValidator = { [weak self] in
            guard let self, !self.isDisposed,
                  self.notificationPhase == .listening,
                  self.connectedPeripheral?.state == .connected,
                  self.liveSessionController.state.isAuthorized,
                  self.liveSessionBindingMatches() else { return false }
            return true
        }
        integration.navigationPromptProvider = { [weak self] in
            guard let self, self.livePhotoID != nil, !self.singleFrame,
                  NiuMapInfoBoxSettings.useBLENiuNavigationPrompt() else { return nil }
            return self.currentBLENavigationPromptProvider?()
        }
        return integration
    }()

    var canRetainWheelAuxiliary: (() -> Bool)?
    var wheelPairingTarget: NiuWheelPairingTarget?
    var wheelPairingPresenter: (() -> UIViewController?)?
    private weak var wheelPairingAlert: UIAlertController?
    private var pendingWheelConfirmationEpoch: Int?
    private var checkedWheelEpoch: Int?
    private let wheelStatusLabel = UILabel()
    private let wheelPreviousButton = UIButton(type: .system)
    private let wheelNextButton = UIButton(type: .system)
    private let wheelCaptureView = NiuWheelCaptureControlsView(frame: .zero)
    private var captureBusCache: (epoch: Int, value: Bool?)?

    private let navigationTestStatusLabel = UILabel()
    private let navigationFamilyControl = UISegmentedControl(
        items: NiuNavigationFamily.allCases.map { $0.title })
    private let navigationCapabilityControl = UISegmentedControl(
        items: NiuNavigationCapability.allCases.map { $0.title })
    private let navigationFixtureControl = UISegmentedControl(
        items: [CWL("成功"), CWL("失败"), CWL("超时")])
    private let navigationCodeField = UITextField()
    private let navigationMetersField = UITextField()
    private let navigationProgressField = UITextField()
    private let navigationRemainingField = UITextField()
    private let navigationHourField = UITextField()
    private let navigationMinuteField = UITextField()
    private let navigationRoadField = UITextField()
    private let navigationPreviewLabel = UILabel()
    private var navigationAssembly: NiuNavigationAssembly?
    private var navigationExtendedRows: [UIView] = []

    // MARK: - Offline vehicle authorization simulation
    // This section drives only the local state engine. It never starts a scan,
    // connects a peripheral, writes a vehicle or calls the authorized integration.

    private let vehicleAuthorizationScenarioButton = UIButton(type: .system)
    private let vehicleAuthorizationStatusLabel = UILabel()
    private let vehicleAuthorizationTraceTextView = UITextView()
    private var selectedVehicleAuthorizationScenario: NiuVehicleAuthorizationSimulationScenario = .success
    private let offlineRouteStatusLabel = UILabel()

    // MARK: - Live vehicle authorization session (opt-in SDK adapter)
    // The built-in Kqi adapter is installed in `viewDidLoad`; trusted code may
    // install another factory explicitly. Without one the section reports a
    // missing SDK and never falls back to the offline simulator or manual data.

    private lazy var liveSessionController: NiuLiveVehicleSessionController = {
        let controller = NiuLiveVehicleSessionController()
        controller.connectionValidator = { [weak self] in
            self?.liveSessionBindingValid() ?? false
        }
        return controller
    }()
    private var liveSessionFactory: NiuLiveVehicleAdapterFactory?
    private var liveSessionTickWorkItem: DispatchWorkItem?
    /// Trusted, same-context post-authorization capabilities for the built-in Kqi
    /// adapter. There is no default transport: when this is nil (or returns nil)
    /// the session is authorization-only and the UI says so. Any returned object
    /// must already be bound to the exact supplied context. When independently
    /// supplied, this resolver stays authoritative and the built-in module
    /// handoff below is not used.
    var kqiAuthorizedCapabilityResolver: ((NiuLiveVehicleConnectionContext)
        -> NiuLiveVehicleAuthorizedCapabilities?)?
    /// Trusted in-process SDK injection point for the optional legacy v10/v20
    /// navigation control module. It is offered only the exact validated
    /// post-grant connection context (after a verified, authorized Kqi grant);
    /// the returned module must prove the same peer/generation/version, real
    /// MTU, readiness and authorized target. There is no default module: when
    /// this is nil or returns nil, BLE image navigation stays disabled with an
    /// explicit Chinese status and no channel is advertised.
    var kqiNavigationControlModuleFactory: ((NiuLiveVehicleConnectionContext)
        -> NiuBLEAuthorizedNavigationModule?)?
    private let kqiNavigationHandoff = NiuBLEAuthorizedNavigationHandoff()
    private var photoReceiptBinding: NiuLiveVehicleConnectionContext?
    private var photoReceiptKey: String?
    private var photoAuthorizationNotice: String?
    private var lastAppliedLiveSessionState: NiuLiveVehicleSessionState = .idle
    private var liveAttachedNavigationSource: AnyObject?
    private var liveNavigationAttachSkipped = false
    private var liveOwnedProjectionSource: NiuWiFiProjectionInfoSource?
    private var liveHotspot: NiuHotspotAdapter?
    private var directStartupProbeToken: UUID?
    private var directStartupProbePending: ((NiuBLEDirectPreflightResult) -> Void)?
    var retainNetworkOwner: ((NiuBluetoothViewController) -> Void)?
    var allowNetworkSubmission: (() -> Bool)?
    var networkSubmissionBlockReason: (() -> String?)?
    var onNetworkSubmissionBlocked: ((String) -> Void)?
    /// Wi-Fi provisioning-only automatic authorization session. It reuses the
    /// selected-device, notification and authorization path without starting
    /// Bluetooth image transfer.
    var provisioningGate: NiuProvisioningAssistGate?
    var provisioningEnvironmentCurrent: (() -> Bool)?
    var onProvisioningState: ((NiuProvisioningHelpState) -> Void)?
    var onProvisioningAuthorized: (() -> Void)?
    private var dashboardRepair = false

    /// The repair page owns a new authorization only. No profile, AP setup or projection follows it.
    func prepareDashboardRepair() {
        dashboardRepair = true
        allowNetworkSubmission = { false }
        onProvisioningAuthorized = { [weak self] in
            DispatchQueue.main.async { [weak self] in self?.confirmDashboardRepair() }
        }
    }

    private func dashboardRepairOwner() -> NiuPhoneHotspot20? {
        guard dashboardRepair, !isDisposed, presentationMode == .networkProvisioning,
              let gate = provisioningGate, gate.canSubmit, provisioningEnvironmentIsCurrent(),
              networkProvisioningSessionCurrent, networkProvisioningProtocolVersion == 21,
              networkProvisioningPeerDigest == gate.presetDigest,
              let peer = connectedPeripheral, NiuKqiCredentialVault.shared.isExactBound(peer.identifier),
              let owner = liveHotspot?.link as? NiuPhoneHotspot20,
              owner.protocolVersion == 21, owner.writeAuthorizationValid, networkIdle(owner),
              transmitCharacteristic?.properties.contains(.write) == true,
              pendingNetwork == nil, !networkWriteInFlight, !pendingFXChallengeWrite else { return nil }
        return owner
    }

    private func confirmDashboardRepair() {
        guard let owner = dashboardRepairOwner(), let gate = provisioningGate,
              let summary = NiuKqiCredentialVault.shared.projectionSummary(),
              let canBus = summary.flags["can_bus"], presentedViewController == nil else {
            finishDashboardRepair(CWL("需要当前车辆的蓝牙 v21 授权和明确的总线类型，未发送重启请求。"))
            return
        }
        let alert = UIAlertController(title: CWL("蓝牙重启仪表（实验）"),
            message: CWL("已授权车辆：{1}", [summary.label]) + "\n\n" +
                NiuDashboardWiFiRepair.finalConfirmationMessage, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: CWL("取消"), style: .cancel) { [weak self] _ in
            self?.navigationController?.popViewController(animated: true)
        })
        alert.addAction(UIAlertAction(title: CWL("已停车，确认重启"), style: .destructive) {
            [weak self, weak owner, weak gate] _ in
            guard let self else { return }
            guard let owner, let gate, self.provisioningGate === gate,
                  self.dashboardRepairOwner() === owner,
                  NiuKqiCredentialVault.shared.projectionSummary() == summary,
                  gate.consumeContinuation(environmentCurrent: self.provisioningEnvironmentIsCurrent()),
                  let op = NiuHotspot20.restartDashboard(canBus: canBus) else {
                self.finishDashboardRepair(CWL("车辆或授权已变化，未发送重启请求。"))
                return
            }
            self.setStatus(CWL("正在等待仪表应答…"))
            self.transmitNetwork(op, owner: owner, timeout: 1) { [weak self] reply in
                let message: String
                if reply == Data([1]), op.result == .success {
                    message = CWL("仪表已应答。请观察仪表，确认重启完成后再手动连接。")
                } else if reply != nil && op.result != .rejected && op.result != .pending {
                    message = CWL("车辆未接受重启请求，未重试。请使用官方小牛 App 检查。")
                } else {
                    message = CWL("未确认重启结果，未自动重试。请先查看仪表状态，避免重复操作。")
                }
                DispatchQueue.main.async { [weak self] in self?.finishDashboardRepair(message) }
            }
        })
        present(alert, animated: true)
    }

    private func finishDashboardRepair(_ message: String) {
        guard dashboardRepair, !isDisposed else { return }
        disposeBluetooth()
        setStatus(message)
        appendDiagnosticLog(.photoStage(message))
        guard navigationController?.topViewController === self,
              UIApplication.shared.applicationState == .active else { return }
        let result = UIAlertController(title: CWL("修复仪表 Wi-Fi"), message: message, preferredStyle: .alert)
        result.addAction(UIAlertAction(title: CWL("完成"), style: .default) { [weak self] _ in
            self?.navigationController?.popViewController(animated: true)
        })
        if let prompt = presentedViewController as? UIAlertController {
            prompt.dismiss(animated: false) { [weak self] in self?.present(result, animated: true) }
        } else {
            present(result, animated: true)
        }
    }
    private var provisioningAuthorizedNotified = false
    var ownsNetworkSession: Bool { liveHotspot?.projectionSessionIsActive == true && liveSessionBindingMatches() }
    /// Internal read-only evidence from the actual connected controller. Missing
    /// connected identity, protocol or current authorization never looks verified.
    var networkProvisioningPeerDigest: String? {
        guard let peripheral = connectedPeripheral, peripheral.state == .connected else { return nil }
        return NiuLocalDashboardProfile.hashIdentifier(peripheral.identifier.uuidString)
    }
    var networkProvisioningProtocolVersion: Int? { niuMatch?.protocolVersion }
    var networkProvisioningSessionCurrent: Bool {
        liveSessionController.state.isAuthorized && liveSessionBindingMatches()
    }
    func networkProvisioningEvidence(matches setup: NiuAuthorizedNetworkSetup?)
        -> (peerDigest: String, protocolVersion: Int)? {
        guard let setup, let hotspot = liveHotspot,
              (hotspot as AnyObject) === (setup as AnyObject),
              hotspot.projectionSessionIsActive,
              networkProvisioningSessionCurrent,
              let peerDigest = networkProvisioningPeerDigest,
              let protocolVersion = networkProvisioningProtocolVersion,
              protocolVersion > 0 else { return nil }
        return (peerDigest, protocolVersion)
    }
    // CoreBluetooth may update peripheral.state before delivering didDisconnectPeripheral.
    // This is permission to wait only, never evidence for a write or projection start.
    func phoneHotspotPollInterruption(matches setup: NiuAuthorizedNetworkSetup,
                                      digest: String, generation: UInt32) -> NiuPhonePollInterruption {
        guard let adapter = liveHotspot, adapter === setup,
              adapter.projectionSessionGeneration == generation,
              let link = adapter.link as? NiuPhoneHotspot20,
              link.phoneHotspotCompatibilityAttemptStillSelected else { return .sessionChanged }
        if link.phoneHotspotObservationInvalidated { return .invalidResponse }
        guard let peer = connectedPeripheral,
              NiuLocalDashboardProfile.hashIdentifier(peer.identifier.uuidString) == digest else {
            return .sessionChanged
        }
        if peer.state != .connected { return .disconnectPending }
        if link.phoneHotspotObservationHasPendingSetupFrame { return .partialResponse }
        return .sessionChanged
    }

    func releaseNetworkSession() { disposeBluetooth() }

    private struct NetworkWritePlan {
        let mode: NiuBLECharacteristicWriteMode
        let type: CBCharacteristicWriteType
        let limit: Int
    }
    private enum NetworkWriteFailure: Error, Equatable {
        case writeModeUnavailable
        case writeLimit(Int)
        case backpressure

        var logReason: String {
            switch self {
            case .writeModeUnavailable:
                return CWL("TX 无可用写入模式（非 FX 场景要求有响应写入）")
            case .writeLimit(let limit):
                return CWL("帧长度不满足当前写入模式上限（上限 {1} 字节）", [String(describing: (limit))])
            case .backpressure:
                return CWL("无响应写入背压（canSendWriteWithoutResponse=false）")
            }
        }
    }

    private final class NetworkRequest {
        let op: NiuHotspot20
        let owner: NiuPhoneHotspot20
        let timeout: TimeInterval
        var deadline: TimeInterval
        let completion: (Data?) -> Void
        var written = false
        var reply: Data?
        var timeoutWorkItem: DispatchWorkItem?
        let preparationFrames: [Data]
        var nextPreparationIndex = 0
        var awaitingPreparationWrite = false
        var primaryWriteSent = false
        var secondaryChallengeHandled = false
        var secondaryChallengeWriteInFlight = false
        var pendingSecondaryChallenges: [Data] = []
        var malformedResponse = false
        var timedOutDuringChallengeWrite = false
        var hasDeferredFinish = false
        var deferredFinishResult: Data?
        let phoneHotspotTimedSetup: Bool
        var credentialWriteState: NiuHotspotCredentialWriteObservationState = .pending
        var noAckSettleWorkItem: DispatchWorkItem?
        var fxTiming: NiuHotspotChallengeTiming?
        var fxTimingWorkItem: DispatchWorkItem?
        var fxReplyIsSuccess: Bool { reply != nil && op.result == .success }
        init(_ op: NiuHotspot20, owner: NiuPhoneHotspot20, timeout: TimeInterval,
             preparationFrames: [Data], completion: @escaping (Data?) -> Void) {
            self.op = op
            self.owner = owner
            self.timeout = timeout
            self.deadline = ProcessInfo.processInfo.systemUptime + timeout
            self.phoneHotspotTimedSetup = op.fxPhoneCompatibility && !op.isQuery &&
                owner.phoneHotspotCompatibilityAttemptStillSelected
            self.completion = completion
            self.preparationFrames = preparationFrames
        }
    }
    private var pendingNetwork: NetworkRequest?
    private var pendingFXChallengeWrite = false
    private var pendingStandaloneFXChallenges: [Data] = []
    private var networkWriteInFlight = false
    private var abandonedWriteCallbacks = 0
    fileprivate func networkIdle(_ owner: NiuPhoneHotspot20) -> Bool {
        liveHotspot?.link === owner && liveSessionBindingMatches() &&
            kqiAuth == nil && instructionPending == nil && navigationProvider == nil &&
            notificationPhase == .listening && notificationEpoch == connectionEpoch
    }

    private func networkWriteMode(for characteristic: CBCharacteristic) -> NiuBLECharacteristicWriteMode? {
        let hotspotSelectedTX = isPhoneHotspotCompatibilityProvisioning
            && characteristic === transmitCharacteristic
            && roleResolution.roles?.transmitUUID.lowercased() == characteristic.uuid.uuidString.lowercased()
        return NiuBLECharacteristicWriteModeSelector.select(
            supportsWrite: characteristic.properties.contains(.write),
            supportsWriteWithoutResponse: characteristic.properties.contains(.writeWithoutResponse),
            allowsWithoutResponseFallback: hotspotSelectedTX)
    }

    private func networkWritePlan(for characteristic: CBCharacteristic,
                                  peer: CBPeripheral,
                                  frameCount: Int) -> Result<NetworkWritePlan, NetworkWriteFailure> {
        guard let mode = networkWriteMode(for: characteristic) else {
            return .failure(.writeModeUnavailable)
        }
        let type: CBCharacteristicWriteType
        let limit: Int
        switch mode {
        case .withResponse:
            type = .withResponse
            limit = peer.maximumWriteValueLength(for: .withResponse)
        case .withoutResponse:
            type = .withoutResponse
            limit = peer.maximumWriteValueLength(for: .withoutResponse)
        }
        guard limit > 0, frameCount > 0, frameCount <= limit else {
            return .failure(.writeLimit(limit))
        }
        if type == .withoutResponse, !peer.canSendWriteWithoutResponse {
            return .failure(.backpressure)
        }
        return .success(NetworkWritePlan(mode: mode, type: type, limit: limit))
    }

    private func logFXProWriteFailure(_ context: String, _ failure: NetworkWriteFailure) {
        appendDiagnosticLog(.photoStage("\(context)：\(failure.logReason)，已中止且未重发"))
    }

    private func phoneHotspotInvalidationLabel(_ reason: NiuHotspotSetupResponseInvalidation) -> String {
        switch reason {
        case .rejected: return CWL("明确拒绝")
        case .wifiOccupied: return CWL("Wi-Fi 通道占用")
        case .bluetoothOccupied: return CWL("蓝牙通道占用")
        case .statusCode(let code): return CWL("未知/拒绝状态码 {1}", [String(describing: (code))])
        case .abnormalCode(let code): return CWL("异常状态码 {1}", [String(describing: (code))])
        case .malformed: return CWL("畸形或不完整回执")
        }
    }

    private func logFXProWriteModeIfNeeded() {
        guard !loggedFXProWriteMode, isPhoneHotspotCompatibilityProvisioning,
              let tx = transmitCharacteristic,
              let mode = networkWriteMode(for: tx) else { return }
        loggedFXProWriteMode = true
        let modeText: String
        switch mode {
        case .withResponse:
            modeText = CWL("有响应写入（系统写回调不等于车辆协议 ACK）")
        case .withoutResponse:
            modeText = CWL("无响应写入（仅本机提交队列，未获得写入确认，不视为成功或车辆协议 ACK）")
        }
        appendDiagnosticLog(.photoStage("手机热点兼容：TX 写入模式=\(modeText)"))
    }

    // Only the selected, already authorized dashboard may participate in a
    // running projection. Never discover or authorize another vehicle here.
    static func dashboardOwner(for peer: String) -> NiuBluetoothViewController? {
        guard let owner = addressOwner, owner.dashboardAdapter(for: peer) != nil else { return nil }
        return owner
    }

    func dashboardAdapter(for peer: String) -> NiuHotspotAdapter? {
        guard NiuDashboardAP.selected(), NiuBLEPreset.selected?.digest == peer,
              networkProvisioningPeerDigest == peer, networkProvisioningProtocolVersion == 21,
              networkProvisioningSessionCurrent, let adapter = liveHotspot,
              adapter.supportsSetup(.instrumentWiFi) else { return nil }
        return adapter
    }

    var retainingDashboardSession: (() -> Bool)?

    // This path can only write the fixed AP command, never a credential
    // submission. The caller has rechecked the live transport and AP state.
    func reopenDashboard(for peer: String, adapter: NiuHotspotAdapter,
                         completion: @escaping (Bool) -> Void) {
        guard retainingDashboardSession?() == true, dashboardAdapter(for: peer) === adapter,
              UIApplication.shared.applicationState == .active, UIApplication.shared.isProtectedDataAvailable,
              adapter.dashboardServiceClosed,
              let owner = adapter.link as? NiuPhoneHotspot20,
              let op = NiuHotspot20.prepareDashboard(protocolVersion: 21, protectedDataAvailable: true)
        else { completion(false); return }
        transmitNetwork(op, owner: owner, timeout: 3.2) { [weak self] reply in
            guard self?.dashboardAdapter(for: peer) === adapter, case .success = op.result,
                  reply == Data([1]) else { completion(false); return }
            completion(true)
        }
    }

    fileprivate func sendNetwork(_ op: NiuHotspot20, owner: NiuPhoneHotspot20, timeout: TimeInterval,
                                 completion: @escaping (Data?) -> Void) {
        precondition(Thread.isMainThread)
        if !op.isQuery, let reason = networkSubmissionBlockReason?() {
            op.clearFrame()
            onNetworkSubmissionBlocked?(reason)
            completion(nil)
            return
        }
        guard op.isQuery || allowNetworkSubmission?() == true else {
            op.clearFrame()
            completion(nil)
            return
        }
        transmitNetwork(op, owner: owner, timeout: timeout, completion: completion)
    }

    private func transmitNetwork(_ op: NiuHotspot20, owner: NiuPhoneHotspot20, timeout: TimeInterval,
                                 completion: @escaping (Data?) -> Void) {
        let negotiated = niuMatch?.protocolVersion
        let protocolMatches: Bool
        if op.fxPhoneCompatibility {
            protocolMatches = op.protocolVersion == 21 && [20, 21].contains(owner.protocolVersion) &&
                negotiated == owner.protocolVersion
        } else {
            protocolMatches = op.protocolVersion == owner.protocolVersion && negotiated == owner.protocolVersion
        }
        let compatibilityPermitted = !op.fxPhoneCompatibility ||
            owner.phoneHotspotCompatibilityAttemptStillSelected
        guard op.dashboardRestart == dashboardRepair,
              !op.dashboardRestart || (provisioningGate?.continuationConsumed == true &&
                  dashboardRepairOwner() === owner),
              pendingNetwork == nil, !pendingFXChallengeWrite, !networkWriteInFlight,
              abandonedWriteCallbacks == 0,
              (op.isQuery ? owner.authorized : owner.writeAuthorizationValid),
              networkIdle(owner),
              protocolMatches, compatibilityPermitted,
              let peer = connectedPeripheral, peer.state == .connected,
              let tx = transmitCharacteristic else {
            op.clearFrame()
            completion(nil)
            return
        }
        let plan: NetworkWritePlan
        switch networkWritePlan(for: tx, peer: peer, frameCount: op.frame.count) {
        case .success(let selected):
            plan = selected
        case .failure(let failure):
            if isPhoneHotspotCompatibilityProvisioning && op.fxPhoneCompatibility {
                logFXProWriteFailure(op.isQuery ? "手机热点兼容：状态查询写入前校验失败"
                                                 : "手机热点兼容：写入前校验失败", failure)
            }
            op.clearFrame()
            completion(nil)
            return
        }
        let preparationFrames: [Data]
        if op.fxPhoneCompatibility && !op.isQuery {
            guard let frames = owner.fxPreparationFrames() else {
                op.clearFrame()
                completion(nil)
                return
            }
            preparationFrames = frames
        } else {
            preparationFrames = []
        }
        let task = NetworkRequest(op, owner: owner, timeout: timeout,
                                  preparationFrames: preparationFrames, completion: completion)
        pendingNetwork = task
        if op.fxPhoneCompatibility && !op.isQuery && !task.preparationFrames.isEmpty {
            // Initialization writes are setup queries (one frame syncs time); only the final
            // credential frame contains the SSID/password, and it is written once.
            let total = Double(task.preparationFrames.count) * NiuHotspot20.fxPreparationSpacing + timeout + 2
            task.deadline = ProcessInfo.processInfo.systemUptime + total
            scheduleNetworkTimeout(task, after: total)
            appendDiagnosticLog(.photoStage(
                "FX 手机热点配网：开始初始化（\(task.preparationFrames.count) 帧，完成间隔 \(Int(NiuHotspot20.fxPreparationSpacing * 1000))ms，随后仅单次提交密码帧）"))
            writeNextFXSetupStep(task)
        } else {
            task.primaryWriteSent = true
            networkWriteInFlight = true
            peer.writeNiuPacket(op.frame, for: tx, type: plan.type)
            op.clearFrame()
            scheduleNetworkTimeout(task, after: timeout)
            if plan.mode == .withoutResponse {
                handleTransportWriteCompletion(peer, characteristic: tx, error: nil,
                                               transportConfirmed: false)
            }
        }
    }

    private func scheduleNetworkTimeout(_ task: NetworkRequest, after delay: TimeInterval) {
        task.timeoutWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self, weak task] in
            guard let self, let task, self.pendingNetwork === task else { return }
            if task.secondaryChallengeWriteInFlight || self.pendingFXChallengeWrite {
                // Never clear the active transaction while a challenge write is
                // still awaiting its callback; finish after that callback.
                task.timedOutDuringChallengeWrite = true
                if task.op.fxPhoneCompatibility {
                    self.appendDiagnosticLog(.photoStage("FX 配网：二次挑战回应写入超时，等待写回调后中止（不重试）"))
                }
                return
            }
            if task.op.fxPhoneCompatibility, !task.op.isQuery,
               task.primaryWriteSent, task.written, task.reply == nil,
               task.credentialWriteState != .pending,
               !task.malformedResponse, task.pendingSecondaryChallenges.isEmpty,
               !task.awaitingPreparationWrite, !self.networkWriteInFlight,
               !task.op.hasPartialResponse,
               task.owner.phoneHotspotCompatibilityAttemptStillSelected,
               !task.owner.phoneHotspotObservationInvalidated, task.owner.writeAuthorizationValid,
               self.liveHotspot?.link === task.owner, self.liveSessionBindingMatches(),
               self.notificationPhase == .listening, self.notificationEpoch == connectionEpoch,
               self.connectedPeripheral?.state == .connected,
               self.allowNetworkSubmission?() == true {
                // Successful write, no ACK/error/malformed/partial response and
                // no pending write: allow read-only verification without
                // fabricating acceptance or retrying credentials.
                task.owner.notePhoneHotspotReadOnlyObservation()
                let writeNote = task.credentialWriteState == .confirmed
                    ? CWL("已确认写入") : CWL("无响应写入仅已排队（未获得写入确认）")
                self.appendDiagnosticLog(.photoStage(
                    "手机热点兼容：密码帧\(writeNote)后等待明确回执超时且无拒绝/错误/部分回执，仅进入只读核实（不视为接受，不重发密码）"))
                self.finishNetwork(nil)
                return
            }
            if task.op.fxPhoneCompatibility, !task.op.isQuery {
                self.appendDiagnosticLog(.photoStage(
                    "手机热点兼容：\(task.primaryWriteSent ? "等待车辆回执" : "初始化阶段")超时或会话/忙状态失效，已中止（不重发密码）"))
            }
            // No transaction identifier. Retire this connection before another request.
            if let peer = self.connectedPeripheral {
                self.central?.cancelPeripheralConnection(peer)
            }
            self.stopLiveVehicleSession()
            self.finishNetwork(nil)
        }
        task.timeoutWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func cancelFXPro2025Timing(_ task: NetworkRequest) {
        task.fxTimingWorkItem?.cancel()
        task.fxTimingWorkItem = nil
        if var timing = task.fxTiming {
            timing.invalidateSchedules()
            task.fxTiming = timing
        }
    }

    private func scheduleFXPro2025Timer(_ task: NetworkRequest, after delay: TimeInterval) {
        precondition(Thread.isMainThread)
        guard pendingNetwork === task, task.phoneHotspotTimedSetup,
              var timing = task.fxTiming else { return }
        task.fxTimingWorkItem?.cancel()
        task.fxTimingWorkItem = nil
        let generation = timing.nextScheduleGeneration()
        task.fxTiming = timing
        let work = DispatchWorkItem { [weak self, weak task] in
            guard let self, let task else { return }
            self.fireFXPro2025Timing(task, generation: generation)
        }
        task.fxTimingWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, delay), execute: work)
    }

    private func fireFXPro2025Timing(_ task: NetworkRequest, generation: UInt64) {
        precondition(Thread.isMainThread)
        guard pendingNetwork === task, task.phoneHotspotTimedSetup,
              task.fxTimingWorkItem != nil,
              let timing = task.fxTiming,
              timing.isCurrent(schedule: generation) else { return }
        task.fxTimingWorkItem = nil
        serviceFXPro2025Timing(task)
    }

    private func serviceFXPro2025Timing(_ task: NetworkRequest) {
        precondition(Thread.isMainThread)
        guard pendingNetwork === task, task.phoneHotspotTimedSetup,
              task.fxTiming != nil else { return }
        cancelFXPro2025Timing(task)
        let now = ProcessInfo.processInfo.systemUptime
        guard now < task.deadline else { return }
        guard task.owner.phoneHotspotCompatibilityAttemptStillSelected,
              !task.owner.phoneHotspotObservationInvalidated,
              task.owner.writeAuthorizationValid, liveHotspot?.link === task.owner,
              liveSessionBindingMatches(), allowNetworkSubmission?() == true,
              notificationPhase == .listening, notificationEpoch == connectionEpoch,
              connectedPeripheral?.state == .connected else {
            finishNetwork(nil)
            return
        }
        guard let timing = task.fxTiming else { return }
        // Existing GATT writes are serialized; their completion callback services again.
        guard !task.secondaryChallengeWriteInFlight, !networkWriteInFlight else { return }
        if let reply = task.reply, !task.fxReplyIsSuccess {
            // Never delay or hide a definitive negative/rejected response.
            finishNetwork(reply)
            return
        }
        if !task.pendingSecondaryChallenges.isEmpty, !task.secondaryChallengeHandled {
            if timing.canReleaseChallenge(at: now) {
                let challenge = task.pendingSecondaryChallenges.removeFirst()
                respondToSecondaryChallenge(task, challenge)
                return
            }
            scheduleFXPro2025Timer(task, after: timing.challengeDelayRemaining(at: now))
            return
        }
        if let reply = task.reply, task.fxReplyIsSuccess {
            if timing.canFinishSuccess(at: now) {
                finishNetwork(reply)
                return
            }
            scheduleFXPro2025Timer(task, after: timing.settleDelayRemaining(at: now))
        }
    }

    private func schedulePhoneHotspotNoAckSettleCheck(_ task: NetworkRequest,
                                                       after delay: TimeInterval) {
        precondition(Thread.isMainThread)
        guard pendingNetwork === task, task.phoneHotspotTimedSetup,
              task.credentialWriteState == .confirmed else { return }
        task.noAckSettleWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self, weak task] in
            guard let self, let task, self.pendingNetwork === task else { return }
            task.noAckSettleWorkItem = nil
            self.checkPhoneHotspotNoAckSettlement(task)
        }
        task.noAckSettleWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, delay), execute: work)
    }

    private func checkPhoneHotspotNoAckSettlement(_ task: NetworkRequest) {
        precondition(Thread.isMainThread)
        guard pendingNetwork === task, task.phoneHotspotTimedSetup,
              let timing = task.fxTiming else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now < task.deadline else { return }
        let attemptValid = task.owner.phoneHotspotCompatibilityAttemptStillSelected &&
            !task.owner.phoneHotspotObservationInvalidated &&
            task.owner.writeAuthorizationValid && liveHotspot?.link === task.owner &&
            liveSessionBindingMatches() && allowNetworkSubmission?() == true &&
            notificationPhase == .listening && notificationEpoch == connectionEpoch &&
            connectedPeripheral?.state == .connected
        let decision = NiuHotspotCredentialSettlePolicy.decision(
            now: now,
            credentialCompletedAt: timing.credentialCompletedAt,
            writeState: task.credentialWriteState,
            replyAbsent: task.reply == nil,
            malformed: task.malformedResponse,
            hasPartialResponse: task.op.hasPartialResponse,
            pendingChallengeCount: task.pendingSecondaryChallenges.count,
            writeInFlight: networkWriteInFlight,
            attemptValid: attemptValid)
        switch decision {
        case .observing:
            guard !task.secondaryChallengeWriteInFlight, !pendingFXChallengeWrite else {
                schedulePhoneHotspotNoAckSettleCheck(task, after: 0.05)
                return
            }
            task.owner.notePhoneHotspotReadOnlyObservation()
            appendDiagnosticLog(.photoStage(
                "手机热点兼容：确认写入后 400ms 内未收到明确回执，仅进入只读核实（不视为接受，不重发密码）"))
            finishNetwork(nil)
        case .wait:
            if task.credentialWriteState == .confirmed,
               task.reply == nil, !task.malformedResponse,
               !task.op.hasPartialResponse, !task.awaitingPreparationWrite {
                schedulePhoneHotspotNoAckSettleCheck(task, after: 0.05)
            }
        case .invalid:
            break
        }
    }

    private func writeNextFXSetupStep(_ task: NetworkRequest) {
        precondition(Thread.isMainThread)
        guard pendingNetwork === task else { return }
        guard liveHotspot?.link === task.owner, task.owner.writeAuthorizationValid,
              task.owner.phoneHotspotCompatibilityAttemptStillSelected,
              !task.owner.phoneHotspotObservationInvalidated,
              networkIdle(task.owner), liveSessionBindingMatches(),
              allowNetworkSubmission?() == true,
              let peer = connectedPeripheral, peer.state == .connected,
              let tx = transmitCharacteristic,
              notificationPhase == .listening, notificationEpoch == connectionEpoch,
              ProcessInfo.processInfo.systemUptime < task.deadline else {
            if task.op.fxPhoneCompatibility, !task.op.isQuery {
                appendDiagnosticLog(.photoStage("FX 手机热点配网：顺序步骤前置校验未通过（会话/忙/授权/超时），已中止且未继续"))
            }
            finishNetwork(nil)
            return
        }
        if task.nextPreparationIndex < task.preparationFrames.count {
            let index = task.nextPreparationIndex + 1
            let frame = task.preparationFrames[task.nextPreparationIndex]
            task.nextPreparationIndex += 1
            let plan: NetworkWritePlan
            switch networkWritePlan(for: tx, peer: peer, frameCount: frame.count) {
            case .success(let selected):
                plan = selected
            case .failure(let failure):
                logFXProWriteFailure(
                    "FX 手机热点配网：初始化帧 \(index)/\(task.preparationFrames.count) 写入前校验失败",
                    failure)
                finishNetwork(nil)
                return
            }
            task.awaitingPreparationWrite = true
            networkWriteInFlight = true
            appendDiagnosticLog(.photoStage(
                "FX 手机热点配网：写入初始化帧 \(index)/\(task.preparationFrames.count)"))
            peer.writeNiuPacket(frame, for: tx, type: plan.type)
            if plan.mode == .withoutResponse {
                handleTransportWriteCompletion(peer, characteristic: tx, error: nil,
                                               transportConfirmed: false)
            }
            return
        }
        guard !task.primaryWriteSent else {
            appendDiagnosticLog(.photoStage("FX 手机热点配网：检测到重复提交密码帧请求，已拒绝且未重发"))
            finishNetwork(nil)
            return
        }
        let frame = task.op.frame
        guard !frame.isEmpty else {
            appendDiagnosticLog(.photoStage("FX 手机热点配网：密码帧为空，已中止且未提交"))
            finishNetwork(nil)
            return
        }
        let plan: NetworkWritePlan
        switch networkWritePlan(for: tx, peer: peer, frameCount: frame.count) {
        case .success(let selected):
            plan = selected
        case .failure(let failure):
            logFXProWriteFailure("FX 手机热点配网：密码帧写入前校验失败", failure)
            finishNetwork(nil)
            return
        }
        task.primaryWriteSent = true
        task.awaitingPreparationWrite = false
        let now = ProcessInfo.processInfo.systemUptime
        task.deadline = now + task.timeout
        scheduleNetworkTimeout(task, after: task.timeout)
        networkWriteInFlight = true
        appendDiagnosticLog(.photoStage("FX 手机热点配网：初始化完成，开始单次提交密码帧（不重发）"))
        peer.writeNiuPacket(frame, for: tx, type: plan.type)
        task.op.clearFrame()
        if plan.mode == .withoutResponse {
            handleTransportWriteCompletion(peer, characteristic: tx, error: nil,
                                           transportConfirmed: false)
        }
    }

    private func respondToSecondaryChallenge(_ task: NetworkRequest, _ challenge: Data) {
        precondition(Thread.isMainThread)
        guard pendingNetwork === task, task.op.fxPhoneCompatibility,
              task.primaryWriteSent, task.secondaryChallengeHandled == false,
              !task.secondaryChallengeWriteInFlight, !pendingFXChallengeWrite,
              !task.owner.hasAnsweredFXChallenge(challenge), !task.owner.fxChallengeLimitReached,
              task.owner.phoneHotspotCompatibilityAttemptStillSelected,
              !task.owner.phoneHotspotObservationInvalidated,
              liveHotspot?.link === task.owner, task.owner.writeAuthorizationValid,
              liveSessionBindingMatches(), networkIdle(task.owner),
              let peer = connectedPeripheral, peer.state == .connected,
              let tx = transmitCharacteristic,
              notificationPhase == .listening, notificationEpoch == connectionEpoch else {
            if task.op.fxPhoneCompatibility {
                appendDiagnosticLog(.photoStage("FX 配网：回应二次挑战前会话/忙状态/特征校验失败，已中止且未重试"))
            }
            finishNetwork(nil)
            return
        }
        guard let reply = task.owner.takeFXSecondaryChallengeReply(challenge) else {
            // A valid challenge without a matching authenticated session key
            // or a repeated unanswered challenge must never proceed.
            if task.op.fxPhoneCompatibility {
                appendDiagnosticLog(.photoStage("FX 配网：二次挑战缺少匹配会话密钥或重复，已中止且未回应"))
            }
            finishNetwork(nil)
            return
        }
        let plan: NetworkWritePlan
        switch networkWritePlan(for: tx, peer: peer, frameCount: reply.count) {
        case .success(let selected):
            plan = selected
        case .failure(let failure):
            if task.op.fxPhoneCompatibility {
                logFXProWriteFailure("FX 配网：二次挑战回应写入前校验失败", failure)
            }
            finishNetwork(nil)
            return
        }
        task.secondaryChallengeHandled = true
        task.secondaryChallengeWriteInFlight = true
        networkWriteInFlight = true
        if task.op.fxPhoneCompatibility {
            appendDiagnosticLog(.photoStage("FX 配网：回应二次挑战（使用既有会话密钥，不重发密码）"))
        }
        peer.writeNiuPacket(reply, for: tx, type: plan.type)
        if plan.mode == .withoutResponse {
            handleTransportWriteCompletion(peer, characteristic: tx, error: nil,
                                           transportConfirmed: false)
        }
    }

    private func finishNetworkIfReady(_ task: NetworkRequest) {
        guard pendingNetwork === task, let reply = task.reply,
              !task.secondaryChallengeWriteInFlight, !networkWriteInFlight,
              task.pendingSecondaryChallenges.isEmpty, !task.hasDeferredFinish else { return }
        if task.phoneHotspotTimedSetup, task.fxReplyIsSuccess {
            guard let timing = task.fxTiming,
                  timing.canFinishSuccess(at: ProcessInfo.processInfo.systemUptime) else {
                serviceFXPro2025Timing(task)
                return
            }
        }
        finishNetwork(reply)
    }

    private func finishNetwork(_ result: Data?) {
        guard let task = pendingNetwork else { return }
        cancelFXPro2025Timing(task)
        task.noAckSettleWorkItem?.cancel()
        task.noAckSettleWorkItem = nil
        if task.secondaryChallengeWriteInFlight {
            task.hasDeferredFinish = true
            task.deferredFinishResult = result
            return
        }
        pendingNetwork = nil
        if networkWriteInFlight {
            // A GATT write callback may still arrive for the abandoned frame.
            abandonedWriteCallbacks += 1
            networkWriteInFlight = false
        }
        task.timeoutWorkItem?.cancel()
        task.timeoutWorkItem = nil
        task.op.clearFrame()
        task.fxTiming = nil
        task.pendingSecondaryChallenges.removeAll()
        task.secondaryChallengeHandled = false
        task.hasDeferredFinish = false
        task.deferredFinishResult = nil
        guard result != nil, liveHotspot?.link === task.owner,
              (task.op.isQuery ? task.owner.authorized : task.owner.writeAuthorizationValid),
              liveSessionBindingMatches(), ProcessInfo.processInfo.systemUptime < task.deadline else {
            task.completion(nil)
            return
        }
        task.completion(result)
    }

    private func abandonPendingNetwork() {
        if networkWriteInFlight {
            abandonedWriteCallbacks += 1
            networkWriteInFlight = false
        }
        pendingFXChallengeWrite = false
        pendingStandaloneFXChallenges.removeAll()
        guard let task = pendingNetwork else { return }
        cancelFXPro2025Timing(task)
        task.noAckSettleWorkItem?.cancel()
        task.noAckSettleWorkItem = nil
        pendingNetwork = nil
        task.timeoutWorkItem?.cancel()
        task.timeoutWorkItem = nil
        task.op.clearFrame()
        task.fxTiming = nil
        task.pendingSecondaryChallenges.removeAll()
        task.secondaryChallengeWriteInFlight = false
        task.hasDeferredFinish = false
        task.deferredFinishResult = nil
        task.completion(nil)
    }
    private var liveValidatedAddress: String?
    private var lastLoggedLiveTraceSequence = 0

    private let liveSessionStatusLabel = UILabel()
    private let liveSessionRouteLabel = UILabel()
    private let liveSessionStartButton = UIButton(type: .system)
    private let liveSessionStopButton = UIButton(type: .system)
    private let liveSessionReadAddressButton = UIButton(type: .system)
    private let liveSessionModeControl = UISegmentedControl(items: [CWL("手机热点"), CWL("已配置网络")])
    private let liveSessionAddressLabel = UILabel()

    /// Bounded, in-memory only. It deliberately survives disconnects and is never
    /// written to disk, uploaded or shared without an explicit user action.
    // Retain the full app-session history across connection and diagnostic sheets.
    private static var diagnosticLog = NiuBLEDiagnosticLog(capacity: 16_384)
    static let diagnosticLogChangedNotification = Notification.Name("NiuBLEDiagnosticLogDidChange")
    static func sessionLogForExport() -> String {
        diagnosticLog.flush(at: Date())
        return diagnosticLog.entryCount == 0 ? "" : diagnosticLogText()
    }
    static func clearSessionLog() {
        let apply = {
            NiuBluetoothViewController.diagnosticLog.clear(at: Date())
            NotificationCenter.default.post(name: NiuBluetoothViewController.diagnosticLogChangedNotification, object: nil)
        }
        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.async(execute: apply)
        }
    }
    /// Shared entry point for BLE events outside this controller. Recording and observers
    /// stay on the main thread; the visible diagnostics page alone schedules UI refresh.
    static func recordDiagnosticEvent(_ event: NiuBLEDiagnosticLog.Event, at date: Date = Date()) {
        let apply = {
            NiuBluetoothViewController.diagnosticLog.record(event, at: date)
            // Persist only public GATT summaries and photo milestones, never payloads or peer IDs.
            if case .photoStage(let text) = event,
               ["GATT v", "蓝牙图片 · ", "进入图片导航 · ", "读取导航状态 · ", "小牛账户 · ",
                "图片传输失败 · ", NiuPhotoCapability.unsupported, NiuPhotoCapability.changed,
                NiuPhotoCapability.busy].contains(where: { text.hasPrefix($0) }) {
                let stamp = NiuBluetoothViewController.logTimeFormatter.string(from: date)
                LocalDiagnosticLog.append("\(stamp)  [蓝牙] \(text)")
            }
            switch event {
            case .connected, .serviceMatched, .limits, .disconnected, .notificationRequest,
                 .notificationConfirmed, .notificationFailed, .notificationTimedOut, .transmitFailure,
                 .kqiAuthorization(_), .wheelPairing(_),
                 .vehicleAuthorization(offline: false, state: _, attempt: _, reason: _):
                let entry = NiuBLEDiagnosticLog.Entry(sequence: 0, timestamp: date, event: event)
                let stamp = NiuBluetoothViewController.logTimeFormatter.string(from: date)
                LocalDiagnosticLog.append("\(stamp)  [蓝牙] \(NiuBluetoothViewController.diagnosticLogLine(entry))")
            default: break
            }
            NotificationCenter.default.post(name: NiuBluetoothViewController.diagnosticLogChangedNotification, object: nil)
        }
        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.async(execute: apply)
        }
    }
    private var logRefreshWorkItem: DispatchWorkItem?
    private var lastLoggedCentralState: CBManagerState?
    private static let logTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return formatter
    }()

    private var maximumDevices: Int { activeScanDeviceLimit }

    override func viewDidLoad() {
        super.viewDidLoad()
        Self.activeControllers.add(self)
        switch presentationMode {
        case .diagnostics: title = CWL("蓝牙连接与调试")
        case .presets: title = CWL("蓝牙预设")
        case .bluetoothManagement: title = CWL("蓝牙管理")
        case .projectionExperiment: title = CWL("连接设置")
        case .singleImageTest: title = CWL("测试发送一张图片")
        case .networkProvisioning: title = dashboardRepair ? CWL("仪表重启授权") : CWL("配网自动授权")
        case .wheelAuxiliary: title = CWL("魔术轮辅助连接")
        }
        if windPhotoEnabled { imageProfile = NiuPhotoField.profile() }
        view.backgroundColor = .systemBackground
        settings = NiuBluetoothSettings.load()
        activeScanDeviceLimit = settings.maximumDevices
        buildLayout()
        if presentationMode == .singleImageTest { prepareTestCard() }
        buildOfflinePreview()
        updateLocalDashboardUI()
        backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.suspendForBackground()
        }
        protectedDataObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.protectedDataDidBecomeAvailableNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.invalidatePhotoContinuity()
            self?.invalidateHotspotContinuity()
        }
        NotificationCenter.default.addObserver(self, selector: #selector(diagnosticLogDidChange),
                                               name: NiuBluetoothViewController.diagnosticLogChangedNotification, object: nil)
        if presentationMode == .networkProvisioning {
            setStatus(provisioningGate?.state.message ?? NiuProvisioningHelpState.noBluetoothSelected.message)
        } else {
            setStatus(managesBluetoothPresets ? CWL("打开仪表蓝牙，将手机靠近仪表。") :
                CWL("尚未开始扫描。点击“扫描附近蓝牙设备”后才会创建蓝牙管理器。"))
        }
        reloadAuthorizedIntegrationSettings()
        refreshDiagnosticLogUI()
        if !managesBluetoothPresets {
            installLiveVehicleAdapterFactory(NiuKqiLiveAdapterFactory(controller: self))
        }
        updateWheelCaptureLiveStatus()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        checkCompatibilityModelStillSelected()
        preferSummarySwitch.isOn = settings.preferAccountSummaryOnScanSave
        reloadAuthorizedIntegrationSettings()
        updateWheelCaptureLiveStatus()
        if managesBluetoothPresets { refreshPresets() }
        if presentationMode == .diagnostics { refreshDiagnosticLogUI() }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        startHomeScan()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if presentationMode == .projectionExperiment && parent != nil { return }
        if presentationMode == .wheelAuxiliary, canRetainWheelAuxiliary?() == true { return }
        if ownsNetworkSession, let retainNetworkOwner {
            retainNetworkOwner(self)
            return
        }
        disposeBluetooth()
    }

    deinit {
        NotificationCenter.default.removeObserver(self, name: NiuBluetoothViewController.diagnosticLogChangedNotification, object: nil)
        if let backgroundObserver {
            NotificationCenter.default.removeObserver(backgroundObserver)
        }
        if let protectedDataObserver {
            NotificationCenter.default.removeObserver(protectedDataObserver)
        }
        liveSessionTickWorkItem?.cancel()
    }

    // MARK: - Layout

    private func buildLayout() {
        if presentationMode == .projectionExperiment {
            view.backgroundColor = .clear
            stack.axis = .vertical
            stack.spacing = 14
            stack.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(stack)
            let bottom = stack.bottomAnchor.constraint(equalTo: view.bottomAnchor)
            bottom.priority = .defaultHigh
            NSLayoutConstraint.activate([
                stack.topAnchor.constraint(equalTo: view.topAnchor),
                stack.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                stack.trailingAnchor.constraint(equalTo: view.trailingAnchor), bottom
            ])
        } else {
            scrollView.alwaysBounceVertical = true
            scrollView.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(scrollView)

            stack.axis = .vertical
            stack.spacing = 18
            stack.alignment = .fill
            stack.translatesAutoresizingMaskIntoConstraints = false
            scrollView.addSubview(stack)

            NSLayoutConstraint.activate([
                scrollView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
                scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                scrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
                stack.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor, constant: 16),
                stack.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor, constant: 16),
                stack.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor, constant: -16),
                stack.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor, constant: -24),
                stack.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor, constant: -32)
            ])

        }
        noticeLabel.text = windPhotoEnabled
            ? photoModelDisplayTitle(NiuPhotoModel.current) + CWL(" · 连接仪表并开启通知后，手动启动车辆授权。先测试一张图片，确认仪表出图再开启连续发送。")
            : CWL("可扫描、连接和查看通知。使用内置图片通道时，请先将当前输出切换到小牛蓝牙投屏。")
        noticeLabel.font = .preferredFont(forTextStyle: .subheadline)
        noticeLabel.textColor = .secondaryLabel
        noticeLabel.numberOfLines = 0

        statusLabel.font = .preferredFont(forTextStyle: .footnote)
        statusLabel.textColor = .secondaryLabel
        statusLabel.numberOfLines = 0

        scanButton.setTitle(CWL("扫描附近蓝牙设备"), for: .normal)
        scanButton.setTitleColor(.white, for: .normal)
        scanButton.titleLabel?.font = .preferredFont(forTextStyle: .headline)
        scanButton.backgroundColor = .systemBlue
        scanButton.layer.cornerRadius = 8
        scanButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        scanButton.addAction(UIAction { [weak self] _ in self?.startScanRequested() }, for: .touchUpInside)

        disconnectButton.setTitle(CWL("断开连接"), for: .normal)
        disconnectButton.setTitleColor(.systemRed, for: .normal)
        disconnectButton.titleLabel?.font = .preferredFont(forTextStyle: .body)
        disconnectButton.layer.borderColor = UIColor.systemRed.cgColor
        disconnectButton.layer.borderWidth = 1
        disconnectButton.layer.cornerRadius = 8
        disconnectButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        disconnectButton.isHidden = true
        disconnectButton.addAction(UIAction { [weak self] _ in self?.disconnectRequested() }, for: .touchUpInside)

        preferSummarySwitch.isOn = settings.preferAccountSummaryOnScanSave
        preferSummarySwitch.setContentHuggingPriority(.required, for: .horizontal)
        preferSummarySwitch.accessibilityLabel = CWL("扫描保存优先使用账号车辆摘要")
        preferSummarySwitch.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            let enabled = self.preferSummarySwitch.isOn
            self.settings.preferAccountSummaryOnScanSave = enabled
            NiuBluetoothSettings.setPreferAccountSummaryOnScanSave(enabled)
        }, for: .valueChanged)

        loopbackButton.setTitle(CWL("单张图片测试（离线）"), for: .normal)
        loopbackButton.setTitleColor(.systemBlue, for: .normal)
        loopbackButton.titleLabel?.font = .preferredFont(forTextStyle: .body)
        loopbackButton.layer.borderColor = UIColor.systemBlue.cgColor
        loopbackButton.layer.borderWidth = 1
        loopbackButton.layer.cornerRadius = 8
        loopbackButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        loopbackButton.addAction(UIAction { [weak self] _ in self?.runLocalLoopback() }, for: .touchUpInside)

        loopbackStatusLabel.font = .preferredFont(forTextStyle: .footnote)
        loopbackStatusLabel.textColor = .secondaryLabel
        loopbackStatusLabel.numberOfLines = 0
        loopbackStatusLabel.text = CWL("依次检查正常传输、丢 1 片和丢 2 片后的图片重组。不会连接车辆。")

        localDashboardStatusLabel.font = .preferredFont(forTextStyle: .footnote)
        localDashboardStatusLabel.textColor = .secondaryLabel
        localDashboardStatusLabel.numberOfLines = 0
        localDashboardGuidanceLabel.font = .preferredFont(forTextStyle: .caption1)
        localDashboardGuidanceLabel.textColor = .secondaryLabel
        localDashboardGuidanceLabel.numberOfLines = 0
        pendingLocalCapability = localProfile?.capability ?? .unknown
        localCapabilityControl.selectedSegmentIndex = NiuLocalCapability.allCases.firstIndex(of: pendingLocalCapability) ?? 0
        localCapabilityControl.addAction(UIAction { [weak self] _ in self?.localCapabilityChanged() }, for: .valueChanged)

        rememberDashboardButton.setTitle(CWL("记住当前仪表"), for: .normal)
        rememberDashboardButton.setTitleColor(.systemBlue, for: .normal)
        rememberDashboardButton.titleLabel?.font = .preferredFont(forTextStyle: .body)
        rememberDashboardButton.layer.borderColor = UIColor.systemBlue.cgColor
        rememberDashboardButton.layer.borderWidth = 1
        rememberDashboardButton.layer.cornerRadius = 8
        rememberDashboardButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        rememberDashboardButton.addAction(UIAction { [weak self] _ in self?.rememberLocalDashboard() }, for: .touchUpInside)

        forgetDashboardButton.setTitle(CWL("忘记仪表"), for: .normal)
        forgetDashboardButton.setTitleColor(.systemRed, for: .normal)
        forgetDashboardButton.titleLabel?.font = .preferredFont(forTextStyle: .body)
        forgetDashboardButton.layer.borderColor = UIColor.systemRed.cgColor
        forgetDashboardButton.layer.borderWidth = 1
        forgetDashboardButton.layer.cornerRadius = 8
        forgetDashboardButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        forgetDashboardButton.addAction(UIAction { [weak self] _ in self?.forgetLocalDashboard() }, for: .touchUpInside)

        notificationStatusLabel.font = .preferredFont(forTextStyle: .footnote)
        notificationStatusLabel.textColor = .secondaryLabel
        notificationStatusLabel.numberOfLines = 0
        notificationStatusLabel.text = CWL("尚未发现可订阅的小牛通知特征。默认关闭；仅精确匹配服务与特征后才可开启。")

        notificationButton.setTitle(CWL("开启通知"), for: .normal)
        notificationButton.setTitleColor(.systemBlue, for: .normal)
        notificationButton.titleLabel?.font = .preferredFont(forTextStyle: .body)
        notificationButton.layer.borderColor = UIColor.systemBlue.cgColor
        notificationButton.layer.borderWidth = 1
        notificationButton.layer.cornerRadius = 8
        notificationButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        notificationButton.isHidden = true
        notificationButton.addAction(UIAction { [weak self] _ in self?.notificationButtonTapped() }, for: .touchUpInside)

        notificationTestStatusLabel.font = .preferredFont(forTextStyle: .footnote)
        notificationTestStatusLabel.textColor = .secondaryLabel
        notificationTestStatusLabel.numberOfLines = 0
        notificationTestStatusLabel.text = CWL("通知配置测试：尚未运行。测试会真实订阅精确匹配的小牛通知，观察约 3 秒后停止并确认已取消订阅；只验证通知配置，不解析、不写入。")

        notificationTestButton.setTitle(CWL("仪表通知配置测试"), for: .normal)
        notificationTestButton.setTitleColor(.systemBlue, for: .normal)
        notificationTestButton.titleLabel?.font = .preferredFont(forTextStyle: .body)
        notificationTestButton.layer.borderColor = UIColor.systemBlue.cgColor
        notificationTestButton.layer.borderWidth = 1
        notificationTestButton.layer.cornerRadius = 8
        notificationTestButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        notificationTestButton.isHidden = true
        notificationTestButton.addAction(UIAction { [weak self] _ in self?.startNotificationConfigurationTest() }, for: .touchUpInside)

        sampleWriteStatusLabel.font = .preferredFont(forTextStyle: .footnote)
        sampleWriteStatusLabel.textColor = .secondaryLabel
        sampleWriteStatusLabel.numberOfLines = 0
        sampleWriteStatusLabel.text = CWL("写入测试：未接入已授权导航适配器，本机不会写入任何特征。接入已授权适配器、连接精确匹配的小牛仪表并确认通知已激活后，可发送一张本地生成的示例导航图。")

        sampleWriteButton.setTitle(CWL("仪表写入测试"), for: .normal)
        sampleWriteButton.setTitleColor(.systemBlue, for: .normal)
        sampleWriteButton.titleLabel?.font = .preferredFont(forTextStyle: .body)
        sampleWriteButton.layer.borderColor = UIColor.systemBlue.cgColor
        sampleWriteButton.layer.borderWidth = 1
        sampleWriteButton.layer.cornerRadius = 8
        sampleWriteButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        sampleWriteButton.isHidden = true
        sampleWriteButton.addAction(UIAction { [weak self] _ in self?.sampleWriteTestTapped() }, for: .touchUpInside)

        logTextView.isEditable = false
        logTextView.isSelectable = true
        logTextView.alwaysBounceVertical = true
        logTextView.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        logTextView.textColor = .label
        logTextView.backgroundColor = .secondarySystemBackground
        logTextView.layer.cornerRadius = 8
        logTextView.textContainerInset = UIEdgeInsets(top: 8, left: 8, bottom: 8, right: 8)
        logTextView.heightAnchor.constraint(equalToConstant: 190).isActive = true
        logTextView.text = CWL("本次蓝牙明细保留在内存，连接与授权摘要保存在本机，不会自动上传。")

        logStatusLabel.font = .preferredFont(forTextStyle: .caption1)
        logStatusLabel.textColor = .secondaryLabel
        logStatusLabel.numberOfLines = 0
        logStatusLabel.text = CWL("诊断日志：记录连接、角色、写入上限、通知请求与结果、TX 写入字节与完成情况、RX 计数及已确认业务 ACK。")

        for (button, title) in [(copyLogButton, CWL("复制日志")),
                                (clearLogButton, CWL("清空本次")),
                                (exportLogButton, CWL("导出蓝牙日志"))] {
            button.setTitle(title, for: .normal)
            button.titleLabel?.font = .preferredFont(forTextStyle: .footnote)
            button.titleLabel?.adjustsFontSizeToFitWidth = true
            button.layer.borderColor = UIColor.systemBlue.cgColor
            button.layer.borderWidth = 1
            button.layer.cornerRadius = 8
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: 40).isActive = true
        }
        copyLogButton.addAction(UIAction { [weak self] _ in self?.copyDiagnosticLog() }, for: .touchUpInside)
        clearLogButton.addAction(UIAction { [weak self] _ in self?.clearDiagnosticLog() }, for: .touchUpInside)
        exportLogButton.addAction(UIAction { [weak self] _ in self?.exportDiagnosticLog() }, for: .touchUpInside)
        let logButtons = UIStackView(arrangedSubviews: [copyLogButton, clearLogButton, exportLogButton])
        logButtons.axis = .horizontal
        logButtons.spacing = 8
        logButtons.distribution = .fillEqually

        for list in [devicesStack, servicesStack, characteristicsStack, previewStack] {
            list.axis = .vertical
            list.spacing = 8
        }
        devicesStack.addArrangedSubview(makePlaceholder(CWL("点击“扫描附近蓝牙设备”后显示结果。")))
        servicesStack.addArrangedSubview(makePlaceholder(CWL("连接设备后显示 GATT 服务。")))
        characteristicsStack.addArrangedSubview(makePlaceholder(CWL("点选服务后显示特征 UUID 与属性。")))

        radioDetailsLabel.font = .preferredFont(forTextStyle: .footnote)
        radioDetailsLabel.textColor = .secondaryLabel
        radioDetailsLabel.numberOfLines = 0
        radioDetailsLabel.text = CWL("未连接。连接后显示系统报告的有响应写入观察上限（不是 MTU）；仅显示，不会写入。")

        niuSummaryLabel.font = .preferredFont(forTextStyle: .footnote)
        niuSummaryLabel.textColor = .secondaryLabel
        niuSummaryLabel.numberOfLines = 0
        niuSummaryLabel.text = CWL("未识别到小牛服务。")

        let previewSection = makeSection(title: CWL("蓝牙导航图片 · 仅离线预览"), views: [previewStack])
        let imageSection = imageTransferSection()
        let magicWheelSection = wheelSection()
        let navigationSection = navigationTestSection()

        stack.addArrangedSubview(noticeLabel)
        let vehicleAuthorizationSection = vehicleAuthorizationTestSection()
        let liveSessionSection = liveVehicleSessionSection()
        if presentationMode == .bluetoothManagement {
            view.backgroundColor = .systemGroupedBackground
            let card = presetGroup()
            card.isLayoutMarginsRelativeArrangement = true
            card.directionalLayoutMargins = .init(top: 14, leading: 14, bottom: 14, trailing: 14)
            card.spacing = 12
            let icon = UIImageView(image: UIImage(systemName: "antenna.radiowaves.left.and.right",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 21, weight: .medium)))
            icon.contentMode = .center
            icon.tintColor = .systemBlue
            icon.backgroundColor = UIColor.systemBlue.withAlphaComponent(0.12)
            icon.layer.cornerRadius = 12
            icon.widthAnchor.constraint(equalToConstant: 46).isActive = true
            icon.heightAnchor.constraint(equalToConstant: 46).isActive = true
            let heading = UILabel()
            heading.text = CWL("添加仪表")
            heading.font = .preferredFont(forTextStyle: .headline)
            heading.adjustsFontForContentSizeCategory = true
            noticeLabel.text = CWL("选中仪表后，投屏时会自动连接。")
            noticeLabel.adjustsFontForContentSizeCategory = true
            let copy = UIStackView(arrangedSubviews: [heading, noticeLabel])
            copy.axis = .vertical
            copy.spacing = 4
            let intro = UIStackView(arrangedSubviews: [icon, copy])
            intro.alignment = .center
            intro.spacing = 12
            card.addArrangedSubview(intro)
            scanButton.backgroundColor = .clear
            var scanStyle = UIButton.Configuration.filled()
            scanStyle.title = CWL("扫描附近仪表")
            scanStyle.image = UIImage(systemName: "magnifyingglass")
            scanStyle.imagePadding = 7
            scanStyle.cornerStyle = .medium
            scanStyle.buttonSize = .large
            scanButton.configuration = scanStyle
            card.addArrangedSubview(scanButton)
            stack.addArrangedSubview(card)
            stack.addArrangedSubview(preferAccountSummaryCard())

            presetList.axis = .vertical
            let saved = makeSection(title: CWL("已保存"), views: [presetList])
            savedPresetSection = saved
            stack.addArrangedSubview(saved)
            vehicleBoundList.axis = .vertical
            let bound = makeSection(title: CWL("当前车辆"), views: [vehicleBoundList])
            bound.isHidden = true
            vehicleBoundSection = bound
            stack.addArrangedSubview(bound)
            refreshPresets()
            clear(devicesStack)
            devicesStack.spacing = 10
            statusLabel.adjustsFontForContentSizeCategory = true
            stack.addArrangedSubview(makeSection(title: CWL("附近设备"), views: [statusLabel, devicesStack]))
            return
        }
        if presentationMode == .presets {
            view.backgroundColor = .systemGroupedBackground
            stack.removeArrangedSubview(noticeLabel)
            noticeLabel.removeFromSuperview()
            presetList.axis = .vertical
            let saved = makeSection(title: CWL("已保存"), views: [presetList])
            savedPresetSection = saved
            stack.addArrangedSubview(saved)
            refreshPresets()
            return
        }
        if presentationMode == .singleImageTest {
            noticeLabel.text = photoModelDisplayTitle(NiuPhotoModel.current) + " · " + (NiuBLEPreset.selected?.name ?? CWL("未选择仪表"))
            liveSessionStatusLabel.isHidden = true
            stack.addArrangedSubview(statusLabel)
            stack.addArrangedSubview(liveSessionStatusLabel)
            stack.addArrangedSubview(imageSection)
            return
        }
        if presentationMode == .networkProvisioning {
            view.backgroundColor = .systemGroupedBackground
            noticeLabel.text = CWL("仅连接所选仪表，授权后自动配网。")
            let badge = UIImageView(image: UIImage(systemName: "antenna.radiowaves.left.and.right",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 21, weight: .semibold)))
            badge.contentMode = .center
            badge.tintColor = .systemBlue
            badge.backgroundColor = UIColor.systemBlue.withAlphaComponent(0.14)
            badge.layer.cornerRadius = 14
            badge.widthAnchor.constraint(equalToConstant: 46).isActive = true
            badge.heightAnchor.constraint(equalToConstant: 46).isActive = true
            let name = UILabel()
            name.text = NiuBLEPreset.selected?.name ?? CWL("所选仪表")
            name.font = .preferredFont(forTextStyle: .headline)
            name.numberOfLines = 0
            let labels = UIStackView(arrangedSubviews: [name, noticeLabel])
            labels.axis = .vertical
            labels.spacing = 4
            let header = UIStackView(arrangedSubviews: [badge, labels])
            header.alignment = .center
            header.spacing = 14
            statusLabel.font = .preferredFont(forTextStyle: .body)
            statusLabel.textColor = .label
            let line = UIView()
            line.backgroundColor = .separator
            line.heightAnchor.constraint(equalToConstant: 0.5).isActive = true
            let card = UIStackView(arrangedSubviews: [header, line, statusLabel, liveSessionStatusLabel])
            card.axis = .vertical
            card.spacing = 14
            card.isLayoutMarginsRelativeArrangement = true
            card.directionalLayoutMargins = .init(top: 18, leading: 16, bottom: 18, trailing: 16)
            card.backgroundColor = .secondarySystemGroupedBackground
            card.layer.cornerRadius = 20
            card.layer.cornerCurve = .continuous
            stack.addArrangedSubview(card)
            return
        }
        if presentationMode == .projectionExperiment {
            noticeLabel.text = photoModelDisplayTitle(NiuPhotoModel.current) + CWL(" · 停车后连接仪表，授权成功且画面就绪后自动连续发送。")
            stack.addArrangedSubview(makeSection(title: CWL("仪表连接"), views: [statusLabel, scanButton, disconnectButton, devicesStack]))
            stack.addArrangedSubview(makeSection(title: CWL("接收通知"), views: [niuSummaryLabel, notificationStatusLabel, notificationButton]))
            stack.addArrangedSubview(liveSessionSection)
            stack.addArrangedSubview(imageSection)
            return
        }
        view.backgroundColor = .systemGroupedBackground
        stack.spacing = 16
        stack.addArrangedSubview(makeSection(title: CWL("连接状态"), views: [statusLabel, scanButton, disconnectButton]))
        stack.addArrangedSubview(makeSection(title: CWL("本地仪表"), views: [
            localDashboardStatusLabel, localCapabilityControl, localDashboardGuidanceLabel,
            rememberDashboardButton, forgetDashboardButton
        ]))
        stack.addArrangedSubview(makeSection(title: CWL("附近设备"), views: [devicesStack]))
        stack.addArrangedSubview(makeSection(title: CWL("GATT 服务"), views: [niuSummaryLabel, servicesStack]))
        stack.addArrangedSubview(makeSection(title: CWL("服务特征"), views: [characteristicsStack]))
        stack.addArrangedSubview(makeSection(title: CWL("实时通知（可选）"), views: [
            notificationStatusLabel, notificationButton
        ]))
        stack.addArrangedSubview(makeSection(title: CWL("仪表诊断测试（仅蓝牙连接与调试）"), views: [
            notificationTestStatusLabel, notificationTestButton,
            sampleWriteStatusLabel, sampleWriteButton
        ]))
        stack.addArrangedSubview(makeSection(title: CWL("BLE 诊断日志"), views: [
            logTextView, logStatusLabel, logButtons
        ]))
        stack.addArrangedSubview(liveSessionSection)
        stack.addArrangedSubview(imageSection)
        stack.addArrangedSubview(magicWheelSection)
        stack.addArrangedSubview(navigationSection)
        stack.addArrangedSubview(vehicleAuthorizationSection)
        stack.addArrangedSubview(makeSection(title: CWL("蓝牙参数"), views: [radioDetailsLabel]))
        stack.addArrangedSubview(previewSection)

        let footer = UILabel()
        footer.font = .preferredFont(forTextStyle: .caption1)
        footer.textColor = .tertiaryLabel
        footer.numberOfLines = 0
        footer.text = CWL("离开此页面会停止扫描、停止通知并断开连接。不保存设备、不记录设备标识、不联网、不请求定位，也不发送任何车辆指令；连接和授权摘要保存在本机，可在诊断页清空，且不会自动上传。")
        stack.addArrangedSubview(footer)
    }

    private func preferAccountSummaryCard() -> UIStackView {
        let card = presetGroup()
        card.isLayoutMarginsRelativeArrangement = true
        card.directionalLayoutMargins = .init(top: 16, leading: 16, bottom: 16, trailing: 16)
        card.spacing = 8

        let title = UILabel()
        title.text = CWL("扫描保存优先使用账号车辆摘要")
        title.font = .preferredFont(forTextStyle: .headline)
        title.adjustsFontForContentSizeCategory = true
        title.numberOfLines = 0
        title.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let row = UIStackView(arrangedSubviews: [title, preferSummarySwitch])
        row.axis = .horizontal
        row.alignment = .center
        row.spacing = 12

        let footer = UILabel()
        footer.text = CWL("开启后，从附近设备保存当前车辆已绑定的蓝牙仪表时，预设名称使用账号车辆摘要；关闭后使用蓝牙广播名。仅影响本机显示名称，不改变设备摘要、绑定或自动连接。")
        footer.font = .preferredFont(forTextStyle: .footnote)
        footer.textColor = .secondaryLabel
        footer.numberOfLines = 0
        footer.adjustsFontForContentSizeCategory = true

        card.addArrangedSubview(row)
        card.addArrangedSubview(footer)
        return card
    }

    private func makeSection(title: String, views: [UIView]) -> UIStackView {
        let titleLabel = UILabel()
        titleLabel.text = title
        titleLabel.font = .preferredFont(forTextStyle: .headline)
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.numberOfLines = 0

        let body = UIStackView(arrangedSubviews: views)
        body.axis = .vertical
        body.spacing = 8

        let section = UIStackView(arrangedSubviews: [titleLabel, body])
        section.axis = .vertical
        section.spacing = 8
        if presentationMode == .diagnostics {
            section.backgroundColor = .secondarySystemGroupedBackground
            section.layer.cornerRadius = 16
            section.layer.cornerCurve = .continuous
            section.isLayoutMarginsRelativeArrangement = true
            section.directionalLayoutMargins = .init(top: 16, leading: 16, bottom: 16, trailing: 16)
        }
        return section
    }

    private func clear(_ list: UIStackView) {
        list.arrangedSubviews.forEach { $0.removeFromSuperview() }
    }

    private func makePlaceholder(_ text: String) -> UILabel {
        let label = UILabel()
        label.text = text
        label.font = .preferredFont(forTextStyle: .footnote)
        label.textColor = .secondaryLabel
        label.numberOfLines = 0
        return label
    }

    private func makeRowButton(_ title: String) -> UIButton {
        let button = UIButton(type: .system)
        button.setTitle(title, for: .normal)
        button.titleLabel?.numberOfLines = 0
        button.titleLabel?.lineBreakMode = .byWordWrapping
        button.titleLabel?.font = .preferredFont(forTextStyle: .body)
        button.contentHorizontalAlignment = .leading
        button.contentEdgeInsets = UIEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
        button.backgroundColor = .secondarySystemBackground
        button.layer.cornerRadius = 8
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        return button
    }

    // MARK: - Adaptive image / wheel / navigation test sections

    private func imageTransferSection() -> UIStackView {
        imageStatusLabel.font = .preferredFont(forTextStyle: .footnote)
        imageStatusLabel.textColor = .secondaryLabel
        imageStatusLabel.numberOfLines = 0
        imageStatusLabel.text = CWL("图片导航：尚未选择图片。默认 345×255、居中裁切填满、单张不超过 9 KiB（首张从 40% 起、后续从 60% 起自动调质），每 30 片一组；图片通道需要已授权会话。")

        if windPhotoEnabled {
            let defaultCompatibilityModel = NiuPhotoModel.current == .play ||
                NiuPhotoModel.current == .nxWindPlus || NiuPhotoModel.current == .fxWindPlus
            imageStatusLabel.text = defaultCompatibilityModel
                ? CWL("{1} · {2}×{3} · 自动调质 · BLE 2.0 兼容模式按兼容时序写入，业务确认独立记录", [String(describing: (photoModelDisplayTitle(NiuPhotoModel.current))), String(describing: (imageProfile.width)), String(describing: (imageProfile.height))])
                : CWL("{1} · {2}×{3} · 自动调质 · 完整回执后再发下一帧", [String(describing: (photoModelDisplayTitle(NiuPhotoModel.current))), String(describing: (imageProfile.width)), String(describing: (imageProfile.height))])
        }
        imagePreviewView.contentMode = .scaleAspectFit
        imagePreviewView.backgroundColor = .black
        imagePreviewView.layer.cornerRadius = 6
        imagePreviewView.clipsToBounds = true
        imagePreviewView.isHidden = true
        imagePreviewView.heightAnchor.constraint(equalToConstant: 150).isActive = true

        for (button, title) in [(imagePickerButton, CWL("选择导航图片…")),
                                (imageContinuousButton, CWL("连续导航图片（本地回环）")),
                                (imageLoopbackButton, CWL("本地回环测试（不发送）")),
                                (imageSendButton, CWL("通过已授权通道发送（一次）")),
                                (livePhotoButton, CWL("连续发送 CarPlay 画面")),
                                (imageStopButton, CWL("停止图片传输"))] {
            button.setTitle(title, for: .normal)
            button.titleLabel?.font = .preferredFont(forTextStyle: .body)
            button.titleLabel?.numberOfLines = 0
            button.layer.borderColor = UIColor.systemBlue.cgColor
            button.layer.borderWidth = 1
            button.layer.cornerRadius = 8
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        }
        livePhotoButton.addAction(UIAction { [weak self] _ in self?.confirmLivePhotos() }, for: .touchUpInside)
        livePhotoButton.isEnabled = false
        imageStopButton.setTitleColor(.systemRed, for: .normal)
        imageStopButton.layer.borderColor = UIColor.systemRed.cgColor
        imageLoopbackButton.isEnabled = false
        imageSendButton.isEnabled = false
        imageStopButton.isEnabled = false
        imagePickerButton.addAction(UIAction { [weak self] _ in self?.pickNavigationImage() },
                                    for: .touchUpInside)
        imageContinuousButton.addAction(UIAction { [weak self] _ in
            self?.presentContinuousNavigationTest()
        }, for: .touchUpInside)
        imageLoopbackButton.addAction(UIAction { [weak self] _ in self?.runImageLoopback() },
                                      for: .touchUpInside)
        imageSendButton.addAction(UIAction { [weak self] _ in self?.confirmImageSend() },
                                  for: .touchUpInside)
        imageStopButton.addAction(UIAction { [weak self] _ in
            self?.stopImageTransfer(allowNavigationExit: true)
        }, for: .touchUpInside)

        let note = makePlaceholder(CWL("本地回环只在本机内存中走同一套分片与确认逻辑；未接入已授权适配器时不会写蓝牙特征，也不代表已传到车辆。"))
        if presentationMode == .singleImageTest {
            imageSendButton.setTitle(CWL("确认发送一张图片"), for: .normal)
            let spec = makePlaceholder(CWL("首图质量") + " \(NiuPhotoField.first.read())% · " +
                CWL("分片上限") + " \(NiuPhotoField.payload.read()) " + CWL("字节"))
            testCardPicker.selectedSegmentIndex = 0
            testCardPicker.addAction(UIAction { [weak self] _ in self?.prepareTestCard() }, for: .valueChanged)
            imagePreviewView.isUserInteractionEnabled = true
            imagePreviewView.isAccessibilityElement = true
            for direction in [UISwipeGestureRecognizer.Direction.left, .right] {
                let swipe = UISwipeGestureRecognizer(target: self, action: #selector(swipeTestCard(_:)))
                swipe.direction = direction
                imagePreviewView.addGestureRecognizer(swipe)
            }
            let hint = makePlaceholder(CWL("左右滑动预览图可切换测试图。"))
            return makeSection(title: CWL("CarWithin · 发送前预览"),
                views: [imagePreviewView, testCardPicker, hint, spec, imageStatusLabel, imageSendButton, imageStopButton])
        }
        if presentationMode == .projectionExperiment {
            return makeSection(title: CWL("图片投屏"), views: [imagePreviewView, imageStatusLabel,
                imagePickerButton, imageSendButton, livePhotoButton, imageStopButton])
        }
        return makeSection(title: CWL("图片导航（自适应）"),
                           views: [imagePreviewView, imageStatusLabel, imagePickerButton,
                                   imageContinuousButton, imageLoopbackButton, imageSendButton,
                                   livePhotoButton, imageStopButton, note])
    }

    private func wheelSection() -> UIStackView {
        wheelStatusLabel.font = .preferredFont(forTextStyle: .footnote)
        wheelStatusLabel.textColor = .secondaryLabel
        wheelStatusLabel.numberOfLines = 0
        wheelStatusLabel.text = CWL("魔术轮默认开启。可在「设置 → 车把按键」中关闭或反转方向。")
        for (button, title) in [(wheelPreviousButton, CWL("本地测试：上一项（缩小）")),
                                (wheelNextButton, CWL("本地测试：下一项（放大）"))] {
            button.setTitle(title, for: .normal)
            button.titleLabel?.font = .preferredFont(forTextStyle: .body)
            button.titleLabel?.numberOfLines = 0
            button.layer.borderColor = UIColor.systemBlue.cgColor
            button.layer.borderWidth = 1
            button.layer.cornerRadius = 8
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        }
        wheelPreviousButton.addAction(UIAction { [weak self] _ in
            self?.runLocalWheelTest(.previous)
        }, for: .touchUpInside)
        wheelNextButton.addAction(UIAction { [weak self] _ in
            self?.runLocalWheelTest(.next)
        }, for: .touchUpInside)
        wheelCaptureView.presentShare = { [weak self] controller in
            (self?.navigationController ?? self)?.present(controller, animated: true)
        }
        wheelCaptureView.update()
        let note = makePlaceholder(CWL("旋转动作可在「车把按键」中设置，双击旋钮固定为下一首。两个按钮是本机测试，不写入车辆，也不计入抓取。抓取仅记录真实蓝牙通知，界面仅预览最近 200 条，手动导出包含本次会话全部通知，蓝牙通知附完整原始字节（HEX）。"))
        return makeSection(title: CWL("魔术轮（实验）"),
                           views: [wheelStatusLabel, wheelPreviousButton, wheelNextButton,
                                   wheelCaptureView, note])
    }

    private func captureCanBusForCurrentConnection() -> Bool? {
        if let cache = captureBusCache, cache.epoch == connectionEpoch { return cache.value }
        let value = NiuKqiCredentialVault.shared.projectionSummary()?.flags["can_bus"]
        captureBusCache = (connectionEpoch, value)
        return value
    }

    private func updateWheelCaptureLiveStatus() {
        let connected: Bool?
        let notificationText: String
        if isDisposed {
            connected = false
            notificationText = CWL("未连接")
        } else if connectedPeripheral?.state == .connected {
            connected = true
            switch notificationPhase {
            case .listening: notificationText = CWL("监听中")
            case .subscribing: notificationText = CWL("订阅中")
            case .stopping: notificationText = CWL("停止中")
            case .off, .stopped: notificationText = CWL("未开启")
            case .timedOut: notificationText = CWL("超时")
            case .error(_): notificationText = CWL("错误")
            default: notificationText = CWL("未知")
            }
        } else if connectingPeripheral != nil {
            connected = false
            notificationText = CWL("未知")
        } else {
            connected = false
            notificationText = CWL("未连接")
        }
        let protocolVersion = connected == true ? (niuMatch?.protocolVersion ?? inferredProtocolVersion) : nil
        let bus = connected == true ? captureCanBusForCurrentConnection() : nil
        let connectionLabel: String? = connectingPeripheral != nil && connected != true ? CWL("连接中") : nil
        NiuWheelCapture.shared.updateLiveStatus(connected: connected,
                                                notificationState: notificationText,
                                                protocolVersion: protocolVersion, canBus: bus,
                                                sourceId: ObjectIdentifier(self),
                                                connectionLabel: connectionLabel)
    }

    private func navigationTestSection() -> UIStackView {
        navigationTestStatusLabel.font = .preferredFont(forTextStyle: .footnote)
        navigationTestStatusLabel.textColor = .secondaryLabel
        navigationTestStatusLabel.numberOfLines = 0
        navigationTestStatusLabel.text = CWL("导航测试：本地组装并校验语义字段。未接入已授权适配器时只做本地预览，不产生 TX。")

        navigationFamilyControl.selectedSegmentIndex = 0
        navigationCapabilityControl.selectedSegmentIndex = 1
        navigationFixtureControl.selectedSegmentIndex = 0
        for control in [navigationFamilyControl, navigationCapabilityControl, navigationFixtureControl] {
            control.addAction(UIAction { [weak self] _ in self?.navigationInputChanged() },
                              for: .valueChanged)
        }

        let digits = [navigationCodeField, navigationMetersField, navigationProgressField,
                      navigationRemainingField, navigationHourField, navigationMinuteField]
        for field in digits {
            field.keyboardType = .numberPad
            field.borderStyle = .roundedRect
            field.textAlignment = .right
            field.widthAnchor.constraint(equalToConstant: 84).isActive = true
            field.addAction(UIAction { [weak self] _ in self?.navigationInputChanged() },
                            for: .editingChanged)
        }
        navigationRoadField.borderStyle = .roundedRect
        navigationRoadField.autocorrectionType = .no
        navigationRoadField.addAction(UIAction { [weak self] _ in self?.navigationInputChanged() },
                                      for: .editingChanged)
        navigationCodeField.text = "2"
        navigationMetersField.text = "300"
        navigationProgressField.text = "42"
        navigationRemainingField.text = "1250"
        navigationHourField.text = "14"
        navigationMinuteField.text = "5"
        navigationRoadField.text = CWL("示例道路名称")

        navigationPreviewLabel.font = .preferredFont(forTextStyle: .footnote)
        navigationPreviewLabel.textColor = .secondaryLabel
        navigationPreviewLabel.numberOfLines = 0

        let runButton = makeRowButton(CWL("本地组装/校验（不发送）"))
        runButton.addAction(UIAction { [weak self] _ in self?.runLocalNavigationAssembly() },
                            for: .touchUpInside)
        let fixtureButton = makeRowButton(CWL("本地结果演练（成功/失败/超时）"))
        fixtureButton.addAction(UIAction { [weak self] _ in self?.runLocalNavigationFixture() },
                                for: .touchUpInside)
        let sendButton = makeRowButton(CWL("通过已授权通道发送一次"))
        sendButton.addAction(UIAction { [weak self] _ in self?.confirmNavigationSend() },
                             for: .touchUpInside)

        let fields = UIStackView(arrangedSubviews: [
            labeledField(CWL("转向码（1 直行 / 2 左转 / 3 右转）"), navigationCodeField),
            labeledField(CWL("当前步剩余米数"), navigationMetersField),
            labeledField(CWL("全程进度 %"), navigationProgressField),
            labeledField(CWL("全程剩余（十米）"), navigationRemainingField),
            labeledField(CWL("ETA 小时"), navigationHourField),
            labeledField(CWL("ETA 分钟"), navigationMinuteField),
            labeledField(CWL("下一道路名（UTF-8 ≤32 字节）"), navigationRoadField)
        ])
        fields.axis = .vertical
        fields.spacing = 8
        navigationExtendedRows = Array(fields.arrangedSubviews.dropFirst(2))
        navigationInputChanged()

        let note = makePlaceholder(CWL("本地测试可自选 DB_PNG_V3 / DB_K_PNG_V3 / ECU_PNG_V4 只用于预览；已授权会话按其自身家族与精简/完整能力执行。不会自动发送，也不编码原始指令。"))
        return makeSection(title: CWL("蓝牙导航测试"),
                           views: [navigationTestStatusLabel, navigationFamilyControl,
                                   navigationCapabilityControl, fields, navigationFixtureControl,
                                   runButton, fixtureButton, sendButton,
                                   navigationPreviewLabel, note])
    }

    private func vehicleAuthorizationTestSection() -> UIStackView {
        let notice = makePlaceholder(CWL("仅本地模拟，不会连接或授权车辆"))
        notice.font = .preferredFont(forTextStyle: .subheadline)
        notice.textColor = .systemRed

        vehicleAuthorizationScenarioButton.titleLabel?.font = .preferredFont(forTextStyle: .body)
        vehicleAuthorizationScenarioButton.titleLabel?.numberOfLines = 0
        vehicleAuthorizationScenarioButton.titleLabel?.lineBreakMode = .byWordWrapping
        vehicleAuthorizationScenarioButton.contentHorizontalAlignment = .leading
        vehicleAuthorizationScenarioButton.contentEdgeInsets = UIEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
        vehicleAuthorizationScenarioButton.backgroundColor = .secondarySystemBackground
        vehicleAuthorizationScenarioButton.layer.cornerRadius = 8
        vehicleAuthorizationScenarioButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        vehicleAuthorizationScenarioButton.showsMenuAsPrimaryAction = true

        vehicleAuthorizationStatusLabel.font = .preferredFont(forTextStyle: .footnote)
        vehicleAuthorizationStatusLabel.textColor = .secondaryLabel
        vehicleAuthorizationStatusLabel.numberOfLines = 0

        vehicleAuthorizationTraceTextView.isEditable = false
        vehicleAuthorizationTraceTextView.isSelectable = true
        vehicleAuthorizationTraceTextView.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        vehicleAuthorizationTraceTextView.backgroundColor = .secondarySystemBackground
        vehicleAuthorizationTraceTextView.layer.cornerRadius = 6
        vehicleAuthorizationTraceTextView.heightAnchor.constraint(equalToConstant: 190).isActive = true

        let runButton = makeRowButton(CWL("运行离线场景（不连接车辆）"))
        runButton.addAction(UIAction { [weak self] _ in
            self?.runOfflineVehicleAuthorizationScenario()
        }, for: .touchUpInside)
        let routeCheckButton = makeRowButton(CWL("离线四路检查（与正式路由同一逻辑）"))
        routeCheckButton.addAction(UIAction { [weak self] _ in
            self?.runOfflineRouteCheck()
        }, for: .touchUpInside)
        let resetButton = makeRowButton(CWL("重置离线模拟（仅清空本区域）"))
        resetButton.addAction(UIAction { [weak self] _ in
            self?.resetOfflineVehicleAuthorizationSimulation()
        }, for: .touchUpInside)

        offlineRouteStatusLabel.font = .preferredFont(forTextStyle: .footnote)
        offlineRouteStatusLabel.textColor = .secondaryLabel
        offlineRouteStatusLabel.numberOfLines = 0
        offlineRouteStatusLabel.text = CWL("离线四路检查尚未运行；不会修改任何生产注册表。")

        let note = makePlaceholder(CWL("场景使用虚拟时间一次性播放，最多 3 次尝试。成功仅代表本地状态机完成，不代表车辆接受、授权或绑定；断开会让旧结果作废，重连只续跑仍在进行的流程。日志仅写入离线前缀、状态、尝试次数和原因码。"))

        vehicleAuthorizationScenarioChanged()
        return makeSection(title: CWL("车辆认证（离线测试）"),
                           views: [notice, vehicleAuthorizationScenarioButton,
                                   vehicleAuthorizationStatusLabel, runButton,
                                   routeCheckButton, offlineRouteStatusLabel,
                                   resetButton,
                                   vehicleAuthorizationTraceTextView, note])
    }

    /// Offline route check: runs the same pure planner as the live section, but
    /// feeds it offline results and hypothetical capability sets. It never
    /// touches the live controller or any production registry.
    private func runOfflineRouteCheck() {
        let result = NiuVehicleAuthorizationSimulation.run(selectedVehicleAuthorizationScenario)
        var lines: [String] = [
            CWL("离线结论：") + vehicleAuthorizationResultText(result),
            CWL("离线模拟下的真实路由：")
        ]
        for status in NiuLiveRoutePlanner.plan(session: .offlineSimulation,
                                               platform: .appleMobile) {
            lines.append("· " + status.summary)
        }
        let previews: [(String, NiuLiveAdapterCapabilitySet)] = [
            (CWL("仅 Wi-Fi 投影能力"), .projectionStatus),
            (CWL("投影 + 蓝牙图片能力"), .all)
        ]
        for (name, capabilities) in previews {
            lines.append(CWL("假设已授权（{1}）：", [String(describing: (name))]))
            for status in NiuLiveRoutePlanner.plan(session: .authorized(capabilities: capabilities),
                                                   platform: .appleMobile) {
                lines.append("· " + status.summary)
            }
        }
        lines.append(CWL("以上仅为离线推演：不会安装离线数据，也不会把模拟成功当作真实授权。"))
        offlineRouteStatusLabel.text = lines.joined(separator: "\n")
    }

    // MARK: - Live vehicle authorization session

    /// Trusted in-process injection point for a live vehicle adapter. The app
    /// installs its built-in Kqi adapter at load; a build that links another SDK
    /// calls this before presenting the page. Nothing else installs a live
    /// provider.
    func installLiveVehicleAdapterFactory(_ factory: NiuLiveVehicleAdapterFactory?) {
        precondition(Thread.isMainThread)
        liveSessionFactory = factory
        liveSessionController.updateFactory(factory)
        applyLiveSessionState()
    }

    /// Runs the NIU two-step verify handshake on the live GATT link.
    /// The completion runs on the main thread exactly once.
    func authenticateKqi(_ credentials: NiuKqiCredentials,
                         completion: @escaping (NiuKqiAuthResult) -> Void) {
        precondition(Thread.isMainThread)
        guard !isDisposed,
              let peripheral = connectedPeripheral,
              let characteristic = transmitCharacteristic,
              notificationPhase == .listening,
              connectionEpoch == notificationEpoch,
              let writeMode = networkWriteMode(for: characteristic) else {
            recordKqiAuthEarlyLocalFailure(credentials: credentials)
            completion(.failed(CWL("蓝牙未连接、通知未开启或写特征不可用")))
            return
        }
        let writeType: CBCharacteristicWriteType = writeMode == .withResponse ? .withResponse : .withoutResponse
        guard peripheral.maximumWriteValueLength(for: writeType) > 0 else {
            recordKqiAuthEarlyLocalFailure(credentials: credentials)
            completion(.failed(CWL("蓝牙未连接、通知未开启或写特征不可用")))
            return
        }
        guard pendingNetwork == nil, kqiAuth == nil else {
            recordKqiAuthEarlyLocalFailure(credentials: credentials)
            completion(.failed(CWL("蓝牙业务进行中")))
            return
        }
        var wheelRevision: UInt64?
        if checksWheelPairing {
            let snapshot = NiuKqiCredentialVault.shared.credentialSnapshot()
            guard snapshot.vehicle?.credential == credentials,
                  snapshot.vehicle?.permits(peripheral.identifier) == true,
                  wheelPairingStillCurrent(snapshot.revision) else {
                appendDiagnosticLog(.wheelPairing(.changed))
                recordKqiAuthEarlyLocalFailure(credentials: credentials)
                completion(.failed(NiuWheelPairingEvent.changed.localizedText()))
                return
            }
            wheelRevision = snapshot.revision
        }
        let verifiedDID: String?
        if isPhoneHotspotCompatibilityProvisioning {
            if let did = fxProTicketVerifiedDIDForCurrentSession(peer: peripheral.identifier,
                                                                 credentials: credentials) {
                verifiedDID = did
            } else if phoneHotspotLegacyNoTicketAuthorized(peer: peripheral.identifier,
                                                           credentials: credentials) {
                // Standard Kqi authorization uses the bound account identity.
                verifiedDID = nil
            } else {
                appendDiagnosticLog(.photoStage(
                    "手机热点兼容：授权前票据/会话校验未通过，未开始车辆授权（TicketVerificationFailed）"))
                completion(.failed(CWL("设备票据未验证或会话已变化，未开始车辆授权或使用其他凭据。")))
                return
            }
        } else {
            verifiedDID = nil
        }
        let session = NiuKqiAuthSession(credentials: credentials, verifiedDID: verifiedDID,
                                        hotspotProtocol: isPhoneHotspotCompatibilityProvisioning ? niuMatch?.protocolVersion : nil)
        let accountVersion = credentials.protocolVersion
        let measuredVersion = niuMatch?.protocolVersion
        let authVersion = (accountVersion == 20 && isPhoneHotspotCompatibilityProvisioning &&
                           measuredVersion == 21) ? 21 : accountVersion
        let binding = kqiAuthBindingState(for: peripheral)
        let listeningAt: TimeInterval? = {
            guard let marker = notificationListeningMarker,
                  marker.epoch == connectionEpoch,
                  notificationEpoch == connectionEpoch else { return nil }
            return marker.uptime
        }()
        kqiAuthRunSequence &+= 1
        let run = KqiAuthRun(
            token: kqiAuthRunSequence,
            connectionEpoch: connectionEpoch,
            accountProtocolVersion: accountVersion,
            measuredProtocolVersion: measuredVersion,
            authProtocolVersion: authVersion,
            binding: binding,
            pacingApplies: NiuKqiAuthTiming.requiresPacing(measuredProtocolVersion: measuredVersion,
                                                           accountProtocolVersion: accountVersion),
            notificationListeningAt: listeningAt,
            vaultCredentialMac: NiuKqiCredentialVault.shared.current(for: peripheral.identifier)?.normalizedMac,
            wheelCredentialRevision: wheelRevision,
            phase: .preparing,
            firstFrameSentAt: nil,
            lastWriteAt: nil,
            lastReplyAt: nil,
            lastReplyKind: nil,
            subscriptionToFirstFrameMilliseconds: nil,
            writeToReplyMilliseconds: nil,
            replyToSecondFrameMilliseconds: nil,
            isPacing: false
        )
        kqiAuthRun = run
        kqiAuth = session
        kqiAuthCompletion = completion
        appendKqiAuthDiagnostic(run)
        switch session.start() {
        case .write(let frameHex):
            scheduleKqiAuthWrite(frameHex, isSecond: false)
        case .done(let result):
            finishKqiAuth(result, failureOutcome: .abnormal)
        }
    }

    func cancelActiveKqiAuthentication() {
        precondition(Thread.isMainThread)
        guard kqiAuth != nil else { return }
        finishKqiAuth(.failed(CWL("车辆认证已取消")), failureOutcome: .localFailure, updateStatus: false)
    }

    private func recordKqiAuthEarlyLocalFailure(credentials: NiuKqiCredentials) {
        let measuredVersion = niuMatch?.protocolVersion
        let authVersion = (credentials.protocolVersion == 20 &&
                           isPhoneHotspotCompatibilityProvisioning &&
                           measuredVersion == 21) ? 21 : credentials.protocolVersion
        let binding: NiuKqiAuthLogBinding
        if let peer = connectedPeripheral, connectionEpoch == notificationEpoch {
            binding = kqiAuthBindingState(for: peer)
        } else {
            binding = .unknown
        }
        let diagnostic = NiuKqiAuthDiagnostic(
            phase: .finished,
            accountProtocolVersion: credentials.protocolVersion,
            measuredProtocolVersion: measuredVersion,
            authProtocolVersion: authVersion,
            binding: binding,
            outcome: .localFailure
        )
        appendDiagnosticLog(.kqiAuthorization(diagnostic))
    }

    private func kqiAuthBindingState(for peripheral: CBPeripheral) -> NiuKqiAuthLogBinding {
        let vault = NiuKqiCredentialVault.shared
        guard vault.projectionSummary() != nil else { return .unknown }
        guard vault.current(for: peripheral.identifier) != nil else { return .mismatched }
        let peerDigest = NiuLocalDashboardProfile.hashIdentifier(peripheral.identifier.uuidString)
        if let selected = NiuBLEPreset.selected?.digest, selected != peerDigest {
            return .mismatched
        }
        if let bound = vault.boundPeerDigest() {
            return bound == peerDigest ? .matched : .mismatched
        }
        return .unbound
    }

    private func appendKqiAuthDiagnostic(_ run: KqiAuthRun,
                                         phase: NiuKqiAuthLogPhase? = nil,
                                         outcome: NiuKqiAuthLogOutcome? = nil) {
        let diagnostic = NiuKqiAuthDiagnostic(
            phase: phase ?? run.phase,
            accountProtocolVersion: run.accountProtocolVersion,
            measuredProtocolVersion: run.measuredProtocolVersion,
            authProtocolVersion: run.authProtocolVersion,
            binding: run.binding,
            subscriptionToFirstFrameMilliseconds: run.subscriptionToFirstFrameMilliseconds,
            writeToReplyMilliseconds: run.writeToReplyMilliseconds,
            replyToSecondFrameMilliseconds: run.replyToSecondFrameMilliseconds,
            replyKind: run.lastReplyKind,
            outcome: outcome
        )
        appendDiagnosticLog(.kqiAuthorization(diagnostic))
    }

    private func kqiMilliseconds(from start: TimeInterval, to end: TimeInterval) -> Int {
        max(0, Int(((end - start) * 1000).rounded()))
    }

    private func cancelPendingKqiAuthWrite() {
        kqiAuthWriteSerial &+= 1
        kqiAuthPendingWrite?.cancel()
        kqiAuthPendingWrite = nil
    }

    private func validateKqiAuthForWrite(_ run: KqiAuthRun) -> Bool {
        guard !isDisposed,
              let peer = connectedPeripheral,
              transmitCharacteristic != nil,
              notificationPhase == .listening,
              notificationEpoch == connectionEpoch,
              connectionEpoch == run.connectionEpoch else {
            finishKqiAuth(.failed(CWL("连接已断开")), failureOutcome: .disconnected)
            return false
        }
        if let expected = run.vaultCredentialMac,
           NiuKqiCredentialVault.shared.current(for: peer.identifier)?.normalizedMac != expected {
            finishKqiAuth(.failed(CWL("车辆凭据已变化，认证已取消")), failureOutcome: .localFailure)
            return false
        }
        return true
    }

    private func scheduleKqiAuthWrite(_ frameHex: String, isSecond: Bool) {
        precondition(Thread.isMainThread)
        guard let run = kqiAuthRun, kqiAuth != nil else { return }
        guard validateKqiAuthForWrite(run) else { return }
        cancelPendingKqiAuthWrite()
        kqiAuthTimeout?.invalidate()
        kqiAuthTimeout = nil
        let now = ProcessInfo.processInfo.systemUptime
        let delay: TimeInterval
        if !run.pacingApplies {
            delay = 0
        } else if isSecond {
            delay = NiuKqiAuthTiming.remainingSecondFrameDelay(now: now,
                                                               validReplyAt: run.lastReplyAt)
        } else {
            delay = NiuKqiAuthTiming.remainingFirstFrameDelay(now: now,
                                                              notificationListeningAt: run.notificationListeningAt)
        }
        if delay <= 0 {
            kqiAuthRun?.isPacing = false
            writeKqiFrame(frameHex, isSecond: isSecond)
            return
        }
        kqiAuthRun?.isPacing = true
        let serial = kqiAuthWriteSerial
        let token = run.token
        let work = DispatchWorkItem { [weak self] in
            guard let self,
                  self.kqiAuthWriteSerial == serial,
                  let current = self.kqiAuthRun,
                  current.token == token,
                  self.kqiAuth != nil else { return }
            self.kqiAuthPendingWrite = nil
            guard self.validateKqiAuthForWrite(current) else { return }
            self.kqiAuthRun?.isPacing = false
            self.writeKqiFrame(frameHex, isSecond: isSecond)
        }
        kqiAuthPendingWrite = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Sends one [NiuInstruction] frame. The header/payload layout is not yet
    /// confirmed against a live capture; a rejected or timed-out reply is
    /// reported as failure with no automatic retry.
    func sendInstruction(_ instruction: NiuInstruction,
                         completion: @escaping (NiuInstructionResult) -> Void) {
        sendInstructionFrame(id: instruction.rawValue, completion: completion)
    }

    /// Sends one `dbcmd2` field read. The code is chosen by the negotiated
    /// protocol version (`0x56` on V2, `0x2F` on V1). Same caveat as
    /// [sendInstruction]: the frame layout is not yet verified, so a rejected
    /// or timed-out reply is reported as failure with no automatic retry.
    func sendFieldRead(_ field: NiuDbField,
                       protocolVersion: Int,
                       completion: @escaping (NiuInstructionResult) -> Void) {
        sendInstructionFrame(id: field.code(protocolVersion: protocolVersion),
                             completion: completion)
    }

    private func sendInstructionFrame(id: UInt32,
                                      completion: @escaping (NiuInstructionResult) -> Void) {
        sendEncodedFrame(NiuInstructionFrame.create(id: id).encoded(), completion: completion)
    }

    /// Sends the experimental V2 (`A5 5A`) container for one `dbcmd2` field.
    ///
    /// The container layout is experimental and unverified on a live link, and
    /// the payload still uses the 16-byte instruction payload as a placeholder.
    /// The real payload is a 32-byte value derived from the authenticated
    /// `hexKey`. Treat any reply as diagnostic only.
    func sendV2FieldRead(_ field: NiuDbField,
                         protocolVersion: Int,
                         completion: @escaping (NiuInstructionResult) -> Void) {
        let code = field.code(protocolVersion: protocolVersion)
        let payload = NiuInstructionFrame.create(id: code).payload
        let frame = NiuV2Frame(command: UInt8(code & 0xFF), payload: payload).encoded()
        sendEncodedFrame(frame, completion: completion)
    }

    private func sendEncodedFrame(_ frame: Data,
                                  completion: @escaping (NiuInstructionResult) -> Void) {
        precondition(Thread.isMainThread)
        guard !isDisposed,
              let peripheral = connectedPeripheral,
              let characteristic = transmitCharacteristic,
              notificationPhase == .listening,
              connectionEpoch == notificationEpoch,
              characteristic.properties.contains(.write),
              peripheral.maximumWriteValueLength(for: .withResponse) > 0 else {
            completion(.failed(CWL("蓝牙未连接、通知未开启或写特征不可用")))
            return
        }
        guard pendingNetwork == nil, instructionPending == nil, kqiAuth == nil else {
            completion(.failed(CWL("通道忙，请稍后重试")))
            return
        }
        instructionPending = completion
        writeInstructionFrame(frame)
    }

    private func writeInstructionFrame(_ frame: Data) {
        precondition(Thread.isMainThread)
        guard instructionPending != nil else { return }
        guard let peripheral = connectedPeripheral,
              let characteristic = transmitCharacteristic,
              notificationPhase == .listening,
              connectionEpoch == notificationEpoch else {
            finishInstruction(.failed(CWL("连接已断开")))
            return
        }
        let limit = peripheral.maximumWriteValueLength(for: .withResponse)
        guard frame.count <= limit, characteristic.properties.contains(.write) else {
            finishInstruction(.failed(CWL("指令帧超出单次写入长度")))
            return
        }
        appendDiagnosticLog(.frame(direction: .tx, bytes: frame.count, hex: "—"))
        instructionTimer?.invalidate()
        instructionTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: false) { [weak self] _ in
            self?.finishInstruction(.failed(CWL("指令响应超时")))
        }
        peripheral.writeNiuPacket(frame, for: characteristic, type: .withResponse)
    }

    private func finishInstruction(_ result: NiuInstructionResult) {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in
                self?.finishInstruction(result)
            }
            return
        }
        instructionTimer?.invalidate()
        instructionTimer = nil
        let completion = instructionPending
        instructionPending = nil
        completion?(result)
    }

    private func writeKqiFrame(_ frameHex: String, isSecond: Bool) {
        precondition(Thread.isMainThread)
        guard let run = kqiAuthRun, kqiAuth != nil else { return }
        guard !isDisposed,
              let peripheral = connectedPeripheral,
              let characteristic = transmitCharacteristic,
              connectedPeripheral === peripheral,
              notificationPhase == .listening,
              connectionEpoch == notificationEpoch,
              connectionEpoch == run.connectionEpoch else {
            finishKqiAuth(.failed(CWL("连接已断开")), failureOutcome: .disconnected)
            return
        }
        if let revision = run.wheelCredentialRevision, !wheelPairingStillCurrent(revision) {
            appendDiagnosticLog(.wheelPairing(.changed))
            finishKqiAuth(.failed(NiuWheelPairingEvent.changed.localizedText()), failureOutcome: .localFailure)
            return
        }
        if let expected = run.vaultCredentialMac,
           NiuKqiCredentialVault.shared.current(for: peripheral.identifier)?.normalizedMac != expected {
            finishKqiAuth(.failed(CWL("车辆凭据已变化，认证已取消")), failureOutcome: .localFailure)
            return
        }
        let frame = Data(NiuKqiCrypto.hexToBytes(frameHex))
        guard !frame.isEmpty else {
            finishKqiAuth(.failed(CWL("认证帧超出单次写入长度")), failureOutcome: .localFailure)
            return
        }
        let plan: NetworkWritePlan
        switch networkWritePlan(for: characteristic, peer: peripheral, frameCount: frame.count) {
        case .success(let selected):
            plan = selected
        case .failure(let failure):
            if isPhoneHotspotCompatibilityProvisioning {
                logFXProWriteFailure("FX 配网：认证帧写入前校验失败", failure)
            }
            if failure == .backpressure {
                finishKqiAuth(.failed(CWL("蓝牙写入背压，已中止且未重发")), failureOutcome: .localFailure)
            } else {
                finishKqiAuth(.failed(CWL("认证帧超出单次写入长度")), failureOutcome: .localFailure)
            }
            return
        }
        appendDiagnosticLog(.frame(direction: .tx, bytes: frame.count, hex: "—"))
        kqiAuthTimeout?.invalidate()
        kqiAuthTimeout = Timer.scheduledTimer(withTimeInterval: 5, repeats: false) { [weak self] _ in
            self?.finishKqiAuth(.failed(CWL("车辆认证超时")), failureOutcome: .timeout)
        }
        let sentAt = ProcessInfo.processInfo.systemUptime
        peripheral.writeNiuPacket(frame, for: characteristic, type: plan.type)
        if var updated = kqiAuthRun, updated.token == run.token {
            if isSecond {
                if let reply = updated.lastReplyAt {
                    updated.replyToSecondFrameMilliseconds = kqiMilliseconds(from: reply, to: sentAt)
                }
                updated.phase = .secondFrame
            } else {
                if let listening = updated.notificationListeningAt {
                    updated.subscriptionToFirstFrameMilliseconds = kqiMilliseconds(from: listening,
                                                                                   to: sentAt)
                }
                if updated.firstFrameSentAt == nil {
                    updated.firstFrameSentAt = sentAt
                }
                updated.phase = .firstFrame
            }
            updated.lastWriteAt = sentAt
            updated.isPacing = false
            kqiAuthRun = updated
            appendKqiAuthDiagnostic(updated)
        }
    }

    private func finishKqiAuth(_ result: NiuKqiAuthResult,
                               failureOutcome: NiuKqiAuthLogOutcome = .abnormal,
                               updateStatus: Bool = true) {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in
                self?.finishKqiAuth(result, failureOutcome: failureOutcome, updateStatus: updateStatus)
            }
            return
        }
        cancelPendingKqiAuthWrite()
        let run = kqiAuthRun
        kqiAuthRun?.isPacing = false
        kqiAuthTimeout?.invalidate()
        kqiAuthTimeout = nil
        let completion = kqiAuthCompletion
        kqiAuth = nil
        kqiAuthCompletion = nil
        kqiAuthRun = nil
        var result = result
        var failureOutcome = failureOutcome
        if case .authorized = result, let revision = run?.wheelCredentialRevision,
           !wheelPairingStillCurrent(revision) {
            appendDiagnosticLog(.wheelPairing(.changed))
            result = .failed(NiuWheelPairingEvent.changed.localizedText())
            failureOutcome = .localFailure
        }
        if let run {
            let outcome: NiuKqiAuthLogOutcome
            switch result {
            case .authorized:
                outcome = .authorized
            case .rejected:
                outcome = .rejected
            case .failed:
                outcome = failureOutcome
            }
            appendKqiAuthDiagnostic(run, phase: .finished, outcome: outcome)
        }
        if updateStatus {
            switch result {
            case .authorized:
                setStatus(CWL("车辆认证完成。"))
            case .rejected(_, let detail):
                setStatus(CWL("车辆拒绝认证：{1}", [String(describing: (detail))]))
            case .failed(let reason):
                setStatus(CWL("车辆认证失败：{1}", [String(describing: (reason))]))
            }
        }
        let target = run?.wheelCredentialRevision == nil ? nil : wheelPairingTarget
        completion?(result)
        // The existing provider performs synchronous binding. Only remember a pair
        // once the vault independently confirms both sides after that callback.
        if let target {
            switch result {
            case .authorized:
                let saved = NiuBLEPreset.rememberVerifiedWheelPair(target)
                appendDiagnosticLog(.wheelPairing(saved ? .saved : .saveFailed))
            case .rejected:
                appendDiagnosticLog(.wheelPairing(.rejected))
            case .failed:
                break
            }
        }
    }

    private func liveVehicleSessionSection() -> UIStackView {
        let notice = makePlaceholder(CWL("真实车辆授权会话：只有你手动点击开始，且设备已连接、已精确匹配小牛服务并开启通知时，才会请求已安装的车辆适配器（本机内置小牛 Kqi 认证）。认证成功不等于具备投影或导航能力；未保存凭证或适配器未提供能力时会明确提示。没有离线或手动回退。离开本页会断开 GATT 并结束会话。"))
        notice.textColor = .secondaryLabel

        liveSessionStatusLabel.font = .preferredFont(forTextStyle: .footnote)
        liveSessionStatusLabel.textColor = .secondaryLabel
        liveSessionStatusLabel.numberOfLines = 0

        liveSessionRouteLabel.font = .preferredFont(forTextStyle: .footnote)
        liveSessionRouteLabel.textColor = .secondaryLabel
        liveSessionRouteLabel.numberOfLines = 0

        styleLiveSessionButton(liveSessionStartButton,
                               title: CWL("开始车辆授权会话（需已连接、匹配且通知已开启）"))
        liveSessionStartButton.addAction(UIAction { [weak self] _ in
            self?.startLiveVehicleSession()
        }, for: .touchUpInside)
        styleLiveSessionButton(liveSessionStopButton,
                               title: CWL("停止会话（解除本页挂接的能力）"))
        liveSessionStopButton.addAction(UIAction { [weak self] _ in
            self?.stopLiveVehicleSession()
        }, for: .touchUpInside)
        styleLiveSessionButton(liveSessionReadAddressButton,
                               title: CWL("读取已验证车辆地址（仅本屏显示，不记录）"))
        liveSessionReadAddressButton.addAction(UIAction { [weak self] _ in
            self?.readLiveSessionProjectionAddress()
        }, for: .touchUpInside)

        liveSessionModeControl.selectedSegmentIndex = 0
        liveSessionModeControl.addAction(UIAction { [weak self] _ in
            self?.liveSessionAddressLabel.text = CWL("切换方式后需重新读取；不会沿用旧地址。")
        }, for: .valueChanged)

        liveSessionAddressLabel.font = .preferredFont(forTextStyle: .footnote)
        liveSessionAddressLabel.textColor = .secondaryLabel
        liveSessionAddressLabel.numberOfLines = 0
        liveSessionAddressLabel.text = CWL("尚未读取车辆地址。读取需已授权会话且适配器提供 Wi-Fi 投影状态；地址不会写入日志或保存。")

        let note = makePlaceholder(CWL("手机热点与已配置网络可读取车辆上报地址，但仍要通过 NiuWiFiProjectionGate 的本机网段校验。iOS 可请求加入仪表已开放的兼容 Wi-Fi 网络，授权不等于 P2P 或自动配对。仪表 Wi-Fi 与其他手动方式保持不变。蓝牙图片需手动发送，且授权不代表仪表已显示成功。"))
        note.textColor = .secondaryLabel

        // A missing SDK is a distinct, visible state before any start.
        let credentialButton = UIButton(type: .system)
        styleLiveSessionButton(
            credentialButton,
            title: CWL("车辆凭据：{1}", [String(describing: (NiuKqiCredentialVault.shared.describe()))])
        )
        credentialButton.addAction(UIAction { [weak self] _ in
            self?.presentKqiCredentialImport()
        }, for: .touchUpInside)
        liveCredentialButton = credentialButton

        let hidStatusButton = UIButton(type: .system)
        styleLiveSessionButton(hidStatusButton, title: CWL("只读指令：获取 HID 状态"))
        hidStatusButton.addAction(UIAction { [weak self] _ in
            self?.sendReadOnlyInstruction(.hidStatus)
        }, for: .touchUpInside)

        let multimediaStatusButton = UIButton(type: .system)
        styleLiveSessionButton(multimediaStatusButton, title: CWL("只读指令：获取多媒体状态"))
        multimediaStatusButton.addAction(UIAction { [weak self] _ in
            self?.sendReadOnlyInstruction(.multimediaStatus)
        }, for: .touchUpInside)

        let projectionInfoButton = UIButton(type: .system)
        styleLiveSessionButton(projectionInfoButton,
                               title: CWL("只读字段：读取投屏信息（按协议版本选 0x56 / 0x2F）"))
        projectionInfoButton.addAction(UIAction { [weak self] _ in
            self?.sendProjectionInfoFieldRead()
        }, for: .touchUpInside)

        let v2ProjectionButton = UIButton(type: .system)
        styleLiveSessionButton(v2ProjectionButton,
                               title: CWL("实验性：V2 A5 5A 读投屏信息（payload 占位）"))
        v2ProjectionButton.addAction(UIAction { [weak self] _ in
            self?.sendV2ProjectionInfoRead()
        }, for: .touchUpInside)

        liveSessionController.updateFactory(liveSessionFactory)
        updateLiveSessionUI()
        if presentationMode == .projectionExperiment || presentationMode == .singleImageTest {
            return makeSection(title: CWL("车辆授权"), views: [credentialButton, liveSessionStatusLabel,
                liveSessionStartButton, liveSessionStopButton])
        }
        return makeSection(title: CWL("车辆授权会话（SDK 适配器）"),
                           views: [notice, liveSessionStatusLabel,
                                   credentialButton,
                                   hidStatusButton, multimediaStatusButton,
                                   projectionInfoButton, v2ProjectionButton,
                                   liveSessionStartButton, liveSessionStopButton,
                                   liveSessionRouteLabel, liveSessionModeControl,
                                   liveSessionReadAddressButton, liveSessionAddressLabel,
                                   note])
    }

    private func styleLiveSessionButton(_ button: UIButton, title: String) {
        button.setTitle(title, for: .normal)
        button.titleLabel?.numberOfLines = 0
        button.titleLabel?.lineBreakMode = .byWordWrapping
        button.titleLabel?.font = .preferredFont(forTextStyle: .body)
        button.contentHorizontalAlignment = .leading
        button.contentEdgeInsets = UIEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
        button.backgroundColor = .secondarySystemBackground
        button.layer.cornerRadius = 8
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
    }

    private func sendReadOnlyInstruction(_ instruction: NiuInstruction) {
        precondition(Thread.isMainThread)
        guard kqiAuth == nil else {
            setStatus(CWL("认证进行中，未发送指令。"))
            return
        }
        setStatus(CWL("{1}：发送中…", [String(describing: (instruction.title))]))
        sendInstruction(instruction) { [weak self] result in
            guard let self else { return }
            let text: String
            switch result {
            case .acknowledged:
                text = CWL("{1}：已确认", [String(describing: (instruction.title))])
            case .rejected:
                text = CWL("{1}：车辆拒绝", [String(describing: (instruction.title))])
            case .failed(let reason):
                text = "\(instruction.title)：\(reason)"
            }
            self.setStatus(CWL(text))
        }
    }

    /// Reads `db_wifi_projection_info` with the field code that matches the
    /// negotiated protocol version (V2 `0x56`, V1 `0x2F`). Read-only, single
    /// shot, no retry.
    private func sendProjectionInfoFieldRead() {
        precondition(Thread.isMainThread)
        guard kqiAuth == nil else {
            setStatus(CWL("认证进行中，未发送字段读取。"))
            return
        }
        let version = inferredProtocolVersion ?? 20
        let field = NiuDbField.projectionInfo
        let label = field.describe(protocolVersion: version)
        setStatus(CWL("{1}：发送中…", [String(describing: (label))]))
        sendFieldRead(field, protocolVersion: version) { [weak self] result in
            guard let self else { return }
            let text: String
            switch result {
            case .acknowledged:
                text = CWL("{1}：已确认", [String(describing: (label))])
            case .rejected:
                text = CWL("{1}：车辆拒绝", [String(describing: (label))])
            case .failed(let reason):
                text = "\(label)：\(reason)"
            }
            self.setStatus(CWL(text))
        }
    }

    /// Sends the experimental V2 (`A5 5A`) projection field read.
    /// The container is experimental and unverified on a live link; the payload
    /// is a placeholder until the authenticated `hexKey` derivation is
    /// implemented. Diagnostic only, no retry.
    private func sendV2ProjectionInfoRead() {
        precondition(Thread.isMainThread)
        guard kqiAuth == nil else {
            setStatus(CWL("认证进行中，未发送 V2 帧。"))
            return
        }
        let field = NiuDbField.projectionInfo
        let code = field.code(protocolVersion: 20)
        let label = String(format: "V2 A5 5A · 0x%02X", code)
        setStatus(CWL("{1}：发送中…", [String(describing: (label))]))
        sendV2FieldRead(field, protocolVersion: 20) { [weak self] result in
            guard let self else { return }
            let text: String
            switch result {
            case .acknowledged:
                text = CWL("{1}：已确认", [String(describing: (label))])
            case .rejected:
                text = CWL("{1}：车辆拒绝", [String(describing: (label))])
            case .failed(let reason):
                text = "\(label)：\(reason)"
            }
            self.setStatus(CWL(text))
        }
    }

    private func updateCredentialButtonTitle() {
        liveCredentialButton?.setTitle(
            CWL("车辆凭据：{1}", [String(describing: (NiuKqiCredentialVault.shared.describe()))]),
            for: .normal
        )
    }

    private func presentKqiCredentialImport() {
        let account = NiuAccountController()
        account.applyRecommendation = applyRecommendation
        account.beforeChange = { [weak self] in self?.stopLiveVehicleSession() }
        account.onChange = { [weak self] in self?.updateCredentialButtonTitle() }
        account.navigationItem.rightBarButtonItem = UIBarButtonItem(
            systemItem: .done, primaryAction: UIAction { [weak account] _ in
                account?.dismiss(animated: true)
            })
        present(UINavigationController(rootViewController: account), animated: true)
    }

    private func liveSessionGate() -> NiuLiveVehicleStartGate {
        guard !isDisposed, let peripheral = connectedPeripheral,
              peripheral.state == .connected else { return .notConnected }
        guard notificationPhase == .listening else { return .notificationsInactive }
        // A matched service plus active notifications is enough for the semantic
        // provider; a Wi-Fi-only session must not require BLE write capability.
        guard niuMatch != nil else { return .notMatched }
        return .ready
    }

    private func liveSessionContext() -> NiuLiveVehicleConnectionContext? {
        guard liveSessionGate() == .ready,
              let peripheral = connectedPeripheral,
              let match = niuMatch else { return nil }
        return NiuLiveVehicleConnectionContext(
            peerIdentifier: peripheral.identifier,
            connectionGeneration: UInt64(connectionEpoch),
            protocolVersion: match.protocolVersion
        )
    }

    private func liveSessionBindingValid() -> Bool {
        guard !isDisposed,
              let context = liveSessionContext(),
              let bound = liveSessionController.context else { return false }
        return context == bound
    }

    private func startLiveVehicleSession() {
        guard !isDisposed else { return }
        guard let context = liveSessionContext() else {
            updateLiveSessionUI()
            liveSessionStatusLabel.text = liveSessionGate().guidance
            return
        }
        lastLoggedLiveTraceSequence = 0
        let rejection = liveSessionController.start(context: context, gate: .ready)
        // Apply the new state first so the rejection message below is not
        // overwritten by the generic status text for the same state.
        applyLiveSessionState()
        if let rejection {
            liveSessionStatusLabel.text = rejection.message
            if presentationMode == .networkProvisioning {
                failProvisioning(rejection.message, reason: .notConnected)
            }
            return
        }
        scheduleLiveSessionTick()
    }

    private func stopLiveVehicleSession() {
        liveSessionTickWorkItem?.cancel()
        liveSessionTickWorkItem = nil
        liveSessionController.cancel()
        applyLiveSessionState()
    }

    /// Bounded-lifetime tick: only while a live request or session exists.
    private func scheduleLiveSessionTick() {
        liveSessionTickWorkItem?.cancel()
        liveSessionTickWorkItem = nil
        let state = liveSessionController.state
        guard state.isActive else { return }
        let interval: TimeInterval = state.isPending ? 0.5 : 2
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.isDisposed else { return }
            self.liveSessionTickWorkItem = nil
            guard self.liveSessionController.state.isActive else { return }
            // Notification loss or a closed GATT binding ends the session here as
            // well, even if a reset callback has not arrived yet.
            guard self.notificationPhase == .listening,
                  self.connectedPeripheral?.state == .connected else {
                self.liveSessionController.connectionLost()
                self.applyLiveSessionState()
                return
            }
            self.liveSessionController.tick(now: ProcessInfo.processInfo.systemUptime)
            self.applyLiveSessionState()
            self.scheduleLiveSessionTick()
        }
        liveSessionTickWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + interval, execute: work)
    }

    private func applyLiveSessionState() {
        guard isViewLoaded, !isDisposed else { return }
        let state = liveSessionController.state
        if state != lastAppliedLiveSessionState {
            let previous = lastAppliedLiveSessionState
            lastAppliedLiveSessionState = state
            invalidatePhotoContinuity()
            invalidateHotspotContinuity()
            if state.isAuthorized && !previous.isAuthorized {
                if windPhotoEnabled { preparePhotoEvidence() }
                installLiveSessionCapabilities()
                photoAutoStart.arm(epoch: connectionEpoch,
                                   projection: presentationMode == .projectionExperiment && windPhotoEnabled,
                                   busy: photoSenderBusy)
            } else if previous.isAuthorized && !state.isAuthorized {
                photoReceiptBinding = nil
                photoReceiptKey = nil
                photoAuthorizationNotice = nil
                photoAutoStart.cancel()
                cancelDirectStartupProbe(CWL("车辆蓝牙会话已结束，本次预检已中止；请重新点击启动。"))
                pendingOutputJPEG = nil
                onConfirmedJPEG?(nil)
                detachLiveSessionCapabilities()
            }
            if niuMatch != nil { updateNIUSummary() }
            if presentationMode == .singleImageTest { updateImageTransferControls() }
        }
        if !state.isActive {
            liveSessionTickWorkItem?.cancel()
            liveSessionTickWorkItem = nil
        }
        if !state.isAuthorized {
            clearLiveValidatedAddress()
        }
        logLiveSessionTrace()
        startAuthorizedPhotosIfReady()
        updateLiveSessionUI()
        reportProvisioningSessionState()
    }

    /// Re-checks the exact bound context before any capability is exposed to the
    /// UI. A stale session or a changed host connection never enables access.
    private func liveSessionBindingMatches() -> Bool {
        guard !isDisposed,
              liveSessionController.isCurrent,
              let context = liveSessionController.context,
              let session = liveSessionController.session,
              let current = liveSessionContext() else { return false }
        return context == current && session.boundContext == context
    }

    /// Built-in Kqi post-grant handoff. An independently supplied resolver or an
    /// already attached foreign provider stays authoritative. Only the exact
    /// validated current grant context reaches the optional trusted module
    /// factory. The built-in photo profile requires explicit output selection.
    func kqiAuthorizedCapabilities(for context: NiuLiveVehicleConnectionContext)
        -> NiuLiveVehicleAuthorizedCapabilities? {
        if let supplied = kqiAuthorizedCapabilityResolver {
            kqiNavigationHandoff.invalidate()
            return supplied(context)
        }
        guard !isDisposed,
              liveSessionContext() == context,
              let session = liveSessionController.session,
              session.boundContext == context,
              session.authorizationProvider.isLiveAuthorizedAdapter,
              session.authorizationProvider.authorizedConnectionGeneration
                == context.connectionGeneration else {
            kqiNavigationHandoff.invalidate()
            return nil
        }
        if !windPhotoEnabled, kqiNavigationControlModuleFactory == nil, navigationProvider == nil,
           let auth = session.authorizationProvider as? NiuKqiAuthorizationProvider,
           let network = auth.phoneHotspot(context, host: self) {
            return NiuLiveVehicleAuthorizedCapabilities(capabilities: [.projectionStatus], projectionStatusSource: network)
        }
        return kqiNavigationHandoff.resolve(
            context: context,
            independentlySuppliedResolver: nil,
            moduleFactory: kqiNavigationControlModuleFactory ?? { [weak self] binding in
                guard let self, self.windPhotoEnabled,
                      let peripheral = self.connectedPeripheral,
                      peripheral.identifier == binding.peerIdentifier,
                      peripheral.state == .connected,
                      let auth = self.liveSessionController.session?.authorizationProvider as? NiuKqiAuthorizationProvider else { return nil }
                let withResponse = peripheral.maximumWriteValueLength(for: .withResponse)
                let withoutResponse = peripheral.maximumWriteValueLength(for: .withoutResponse)
                let observed = [withResponse, withoutResponse].filter { $0 > 0 }.min() ?? 0
                guard observed > 0 else { return nil }
                return auth.photoChannel(binding, mtu: min(517, max(23, observed + 3)))
            },
            hostBindingIsCurrent: { [weak self] in
                guard let self else { return false }
                return self.liveSessionContext() == context
                    && self.liveSessionController.session?.boundContext == context
                    && self.liveSessionController.session?.authorizationProvider
                        .authorizedConnectionGeneration == context.connectionGeneration
            },
            hasForeignNavigationProvider: { [weak self] in
                guard let self else { return true }
                guard let current = self.navigationProvider else { return false }
                let handoffObject: AnyObject? = self.kqiNavigationHandoff.provider
                    .map { $0 as AnyObject }
                return (current as AnyObject) !== handoffObject
            }
        )
    }

    private static weak var addressOwner: NiuBluetoothViewController?
    private static let activeControllers = NSHashTable<NiuBluetoothViewController>.weakObjects()

    /// True when another controller is scanning, connecting or connected, so the
    /// Wi-Fi auxiliary scanner never competes with a manual diagnostics/preset page.
    static func hasActiveController(otherThan excluded: NiuBluetoothViewController? = nil) -> Bool {
        activeControllers.allObjects.contains { controller in
            guard controller !== excluded, !controller.isDisposed else { return false }
            return controller.connectedPeripheral != nil || controller.connectingPeripheral != nil ||
                controller.isScanning || controller.isViewLoaded
        }
    }
    private var addressEpoch = UUID()
    private var addressObservation: (ip: String?, time: TimeInterval, ready: Bool, state: NiuHotspotState)?

    /// Live presence from existing controllers only; nil means there is no
    /// authoritative Bluetooth status to report as disconnected/unauthorized.
    static var connectionPresence: NiuBluetoothConnectionPresence? {
        let controllers = activeControllers.allObjects
        guard !controllers.isEmpty else { return nil }
        if controllers.contains(where: { $0.connectingPeripheral != nil }) { return nil }
        let connected = controllers.filter { $0.connectedPeripheral?.state == .connected }
        if connected.isEmpty { return .disconnected }
        if connected.contains(where: { owner in
            owner.liveSessionController.state.isAuthorized && owner.liveSessionBindingMatches()
        }) { return .authorized }
        return .connectedUnauthorized
    }

    static var liveDashboardEpoch: UUID? {
        guard let owner = addressOwner, owner.liveSessionController.state.isAuthorized,
              owner.liveSessionBindingMatches() else { return nil }
        return owner.addressEpoch
    }

    static var liveDashboardUsesV21: Bool {
        liveDashboardEpoch != nil && addressOwner?.networkProvisioningProtocolVersion == 21
    }

    static var liveDashboardProgress: NiuHotspotState {
        guard liveDashboardEpoch != nil, let value = addressOwner?.addressObservation,
              ProcessInfo.processInfo.systemUptime - value.time <= 15 else { return .unknown }
        return value.state
    }

    /// Passive status only. No raw control writes or inferred TCP-ready flag.
    static func liveDashboardHint() -> (ip: String, epoch: UUID, ready: Bool)? {
        guard let owner = addressOwner,
              owner.liveSessionController.state.isAuthorized, owner.liveSessionBindingMatches(),
              let value = owner.addressObservation, let ip = value.ip,
              ProcessInfo.processInfo.systemUptime - value.time <= 15 else { return nil }
        return (ip, owner.addressEpoch, value.ready)
    }

    /// NX direct startup asks the one already-authorized, current-vehicle-bound,
    /// notification-active controller for a read-only occupancy/service check.
    /// Returns false when no such live BLE controller exists (startup keeps the
    /// manually joined direct network usable and reports unverified).
    static func requestDirectStartupOccupancyProbe(
        completion: @escaping (NiuBLEDirectPreflightResult) -> Void
    ) -> Bool {
        let work = { () -> Bool in
            guard let owner = activeControllers.allObjects.first(where: {
                $0.directStartupProbeEligible
            }) else { return false }
            owner.beginDirectStartupOccupancyProbe(completion: completion)
            return true
        }
        if Thread.isMainThread { return work() }
        return DispatchQueue.main.sync { work() }
    }

    /// Opaque, read-only identifier for the currently eligible BLE vehicle/
    /// session/projection source. Returns nil whenever authorization, current
    /// vehicle binding, notifications, connection or source is uncertain.
    static func currentDirectStartupBinding() -> NiuDirectStartupBLEBinding? {
        let work = { () -> NiuDirectStartupBLEBinding? in
            guard let owner = activeControllers.allObjects.first(where: {
                $0.directStartupProbeEligible
            }),
            let coordinator = owner.liveOwnedProjectionSource as? NiuProjectionSessionCoordinator,
            let context = owner.liveSessionController.context else { return nil }
            let generation = coordinator.projectionConnectionGeneration
            let activation = coordinator.projectionActivationToken
            guard generation > 0, activation > 0,
                  UInt64(generation) == context.connectionGeneration,
                  owner.liveSessionBindingMatches() else { return nil }
            return NiuDirectStartupBLEBinding(sessionEpoch: owner.addressEpoch,
                                              sourceGeneration: generation,
                                              sourceActivation: activation)
        }
        if Thread.isMainThread { return work() }
        return DispatchQueue.main.sync { work() }
    }

    /// Only an already-authorized, current-vehicle-bound, notification-active
    /// controller is used for NX direct occupancy/service preflight.
    private var directStartupProbeEligible: Bool {
        guard !isDisposed,
              liveSessionController.state.isAuthorized,
              liveSessionBindingMatches(),
              let peripheral = connectedPeripheral, peripheral.state == .connected,
              notificationPhase == .listening, notificationEpoch == connectionEpoch,
              let adapter = liveHotspot, adapter.projectionSessionIsActive,
              let coordinator = liveOwnedProjectionSource as? NiuProjectionSessionCoordinator,
              NiuAuthorizedVehicleAdapterRegistry.shared.projectionInfoSource === coordinator,
              let evidence = networkProvisioningEvidence(matches: coordinator.networkSetup),
              let summary = NiuKqiCredentialVault.shared.projectionSummary(),
              let bound = summary.boundPeerDigest, !bound.isEmpty,
              NiuKqiCredentialVault.shared.boundPeerDigest() == bound,
              evidence.peerDigest == bound,
              let vehicle = NiuKqiCredentialVault.shared.selectedVehicle(), !vehicle.isEmpty,
              let context = liveSessionController.context,
              let session = liveSessionController.session,
              context == session.boundContext,
              liveSessionContext() == context,
              let auth = session.authorizationProvider as? NiuKqiAuthorizationProvider,
              auth.authorizedConnectionGeneration == context.connectionGeneration else {
            return false
        }
        return true
    }

    private func beginDirectStartupOccupancyProbe(
        completion: @escaping (NiuBLEDirectPreflightResult) -> Void
    ) {
        guard directStartupProbeEligible,
              let adapter = liveHotspot,
              let coordinator = liveOwnedProjectionSource as? NiuProjectionSessionCoordinator else {
            completion(.cancelled(CWL("仪表蓝牙授权、当前车辆绑定或通知状态已变化，本次预检未继续；请重新点击启动。")))
            return
        }
        guard directStartupProbePending == nil else {
            completion(.cancelled(CWL("已有蓝牙只读核验进行中，本次不并发写入也未启动；请等待当前核验或重新点击启动。")))
            return
        }
        let generation = coordinator.projectionConnectionGeneration
        guard generation > 0,
              let context = liveSessionController.context,
              UInt64(generation) == context.connectionGeneration,
              let session = liveSessionController.session,
              session.boundContext == context else {
            completion(.cancelled(CWL("车辆蓝牙会话代次已变化，本次预检已中止；请重新点击启动。")))
            return
        }
        let token = UUID()
        directStartupProbeToken = token
        directStartupProbePending = completion
        adapter.probeDirectStartupOccupancy(generation: generation) { [weak self] result in
            DispatchQueue.main.async {
                guard let self, self.directStartupProbeToken == token,
                      let pending = self.directStartupProbePending else { return }
                self.directStartupProbeToken = nil
                self.directStartupProbePending = nil
                guard self.directStartupProbeEligible,
                      let current = self.liveOwnedProjectionSource as? NiuProjectionSessionCoordinator,
                      current === coordinator,
                      current.projectionConnectionGeneration == generation else {
                    pending(.cancelled(CWL("车辆、代次或蓝牙绑定已变化，本次预检未继续且未启动；请重新点击启动。")))
                    return
                }
                pending(result)
            }
        }
    }

    private func cancelDirectStartupProbe(_ reason: String) {
        guard let pending = directStartupProbePending else { return }
        directStartupProbeToken = nil
        directStartupProbePending = nil
        pending(.cancelled(reason))
    }

    private func installLiveSessionCapabilities() {
        guard liveSessionBindingMatches(),
              liveSessionController.session != nil else { return }
        addressEpoch = UUID()
        addressObservation = nil
        Self.addressOwner = self
        // Only sources resolved and published at the verified grant are used. A
        // pre-handshake snapshot or an unvalidated session property never binds.
        let capabilities = liveSessionController.capabilities
        if capabilities.contains(.bluetoothNavigation),
           let navigation = liveSessionController.bluetoothNavigationSource
            as? NiuBLEAuthorizedNavigationProvider {
            let existing: AnyObject? = navigationProvider.map { $0 as AnyObject }
            if existing == nil || existing === liveAttachedNavigationSource {
                liveAttachedNavigationSource = navigation as AnyObject
                liveNavigationAttachSkipped = false
                attachAuthorizedNavigationProvider(navigation)
            } else {
                // Never override an independently injected navigation binding.
                if let handoffProvider = kqiNavigationHandoff.provider,
                   (handoffProvider as AnyObject) === (navigation as AnyObject) {
                    kqiNavigationHandoff.invalidate()
                }
                liveNavigationAttachSkipped = true
            }
        }
        if capabilities.contains(.projectionStatus),
           let projection = liveSessionController.projectionStatusSource
            as? NiuWiFiProjectionInfoSource {
            installLiveProjectionSource(projection)
        } else if capabilities.contains(.projectionStatus),
                  let business = liveSessionController.projectionStatusSource as? NiuHotspotBusiness {
            let adapter = NiuHotspotAdapter(business)
            let coordinator = NiuProjectionSessionCoordinator()
            coordinator.activate(provider: adapter, mode: NiuWifiLinkSettings.load().mode,
                                 localAddresses: ReceiverConfiguration.localIPv4Interfaces().map(\.address))
            // Registration itself asks whether the navigation slot is idle.
            liveHotspot = adapter
            installLiveProjectionSource(coordinator)
            if liveOwnedProjectionSource !== coordinator {
                liveHotspot = nil
                coordinator.deactivate()
            }
        }
    }

    private func installLiveProjectionSource(_ source: NiuWiFiProjectionInfoSource) {
        guard liveSessionBindingMatches(),
              let context = liveSessionController.context,
              source.projectionConnectionGeneration > 0,
              UInt64(source.projectionConnectionGeneration) == context.connectionGeneration else {
            return
        }
        let registry = NiuAuthorizedVehicleAdapterRegistry.shared
        // An independently installed coordinator or source always wins.
        guard registry.installedProjectionCoordinator == nil else { return }
        let current = registry.projectionInfoSource
        guard current == nil || current === source || current === liveOwnedProjectionSource else {
            return
        }
        pageProjectionSource = source
        liveOwnedProjectionSource = source
        registry.projectionInfoSource = source
    }

    private func detachLiveSessionCapabilities() {
        cancelDirectStartupProbe(CWL("车辆蓝牙授权已结束，本次预检已中止；请重新点击启动。"))
        if Self.addressOwner === self { Self.addressOwner = nil }
        addressObservation = nil
        if let source = liveAttachedNavigationSource,
           let current = navigationProvider,
           (current as AnyObject) === source {
            if authorizedIntegration.isTransferActive {
                stopImageTransfer()
            }
            if sampleWriteSender != nil {
                cancelSampleWriteTest(detail: CWL("已授权会话结束，已停止后续写入。"))
            }
            if let handoffProvider = kqiNavigationHandoff.provider,
               (handoffProvider as AnyObject) === source {
                kqiNavigationHandoff.invalidate()
            }
            attachAuthorizedNavigationProvider(nil)
        }
        kqiNavigationHandoff.invalidate()
        liveAttachedNavigationSource = nil
        liveNavigationAttachSkipped = false
        let registry = NiuAuthorizedVehicleAdapterRegistry.shared
        if let owned = liveOwnedProjectionSource {
            if registry.projectionInfoSource === owned {
                registry.projectionInfoSource = nil
            }
            if pageProjectionSource === owned {
                pageProjectionSource = nil
            }
        }
        if liveHotspot != nil { (liveOwnedProjectionSource as? NiuProjectionSessionCoordinator)?.deactivate() }
        liveHotspot = nil
        finishNetwork(nil)
        liveOwnedProjectionSource = nil
        clearLiveValidatedAddress()
    }

    private func clearLiveValidatedAddress(
        message: String = CWL("会话已结束：本页显示的地址已清除，不会保留或记录。")
    ) {
        guard liveValidatedAddress != nil else { return }
        liveValidatedAddress = nil
        liveSessionAddressLabel.text = message
    }

    /// A projection source is usable only when the session is still current, the
    /// source is the one this page registered, the registry still owns it, and
    /// its generation equals the bound connection generation. The source
    /// generation is never copied into the bound context.
    private func liveProjectionSource() -> NiuWiFiProjectionInfoSource? {
        guard liveSessionBindingMatches(),
              liveSessionController.capabilities.contains(.projectionStatus),
              let context = liveSessionController.context,
              let registered = liveSessionController.projectionStatusSource,
              let source = liveOwnedProjectionSource,
              registered === source || (liveHotspot?.link === registered && source is NiuProjectionSessionCoordinator),
              NiuAuthorizedVehicleAdapterRegistry.shared.projectionInfoSource === source,
              source.projectionConnectionGeneration > 0,
              UInt64(source.projectionConnectionGeneration) == context.connectionGeneration,
              source.projectionInfoReady else { return nil }
        return source
    }

    private func logLiveSessionTrace() {
        for event in liveSessionController.trace
        where event.sequence > lastLoggedLiveTraceSequence {
            lastLoggedLiveTraceSequence = event.sequence
            appendDiagnosticLog(.vehicleAuthorization(offline: false,
                                                      state: event.state,
                                                      attempt: event.attempt,
                                                      reason: event.reason))
        }
    }

    private func updateLiveSessionUI() {
        guard isViewLoaded else { return }
        let state = liveSessionController.state
        liveSessionStatusLabel.text = liveSessionStatusText(state)
        onProjectionChange?()
        let plan = NiuLiveRoutePlanner.plan(session: NiuLiveRouteSession.live(state),
                                            platform: .appleMobile)
        var routeLines = plan.map { "· " + $0.summary }
        if let bleNote = liveSessionBLECapabilityText(state) {
            routeLines.append(bleNote)
        }
        liveSessionRouteLabel.text = routeLines.joined(separator: "\n")
        liveSessionStartButton.isEnabled = !isDisposed && !state.isActive
        liveSessionStopButton.isEnabled = !isDisposed && state.isActive
        if state.isAuthorized {
            if liveProjectionSource() == nil {
                clearLiveValidatedAddress(
                    message: CWL("车辆投影来源已变化或未就绪，本页地址已失效；请重新读取。"))
            }
        } else {
            clearLiveValidatedAddress()
        }
        let canRead = !isDisposed && liveProjectionSource() != nil
        liveSessionModeControl.isEnabled = canRead
        liveSessionReadAddressButton.isEnabled = canRead
    }

    /// Real BLE-image availability, not just the declared capability: the bound
    /// navigation object must be the attached provider, it must be live, and it
    /// must offer its own verified ACK decoding before image tests can run.
    private func liveSessionBLECapabilityText(_ state: NiuLiveVehicleSessionState) -> String? {
        guard state.isAuthorized else { return nil }
        if windPhotoEnabled, let photoAuthorizationNotice { return CWL(photoAuthorizationNotice) }
        guard liveSessionController.capabilities.contains(.bluetoothNavigation) else {
            if let current = navigationProvider,
               (current as AnyObject) !== liveAttachedNavigationSource {
                return CWL("蓝牙图片：本会话未发布蓝牙导航能力，保留独立绑定；不会自动发送。")
            }
            return CWL("蓝牙图片：已授权，但未提供受支持的导航控制模块；通道保持禁用，不会发送。")
        }
        if liveNavigationAttachSkipped {
            return CWL("蓝牙图片：已有独立导航绑定，本页未覆盖；不会自动发送。")
        }
        guard let bound = liveSessionController.bluetoothNavigationSource,
              let provider = navigationProvider,
              (provider as AnyObject) === bound,
              isNavigationProviderLive(provider) else {
            return CWL("蓝牙图片：已授权但写通道未就绪（连接、通知或绑定变化），不会发送。")
        }
        if !(provider is NiuBLEAuthorizedNavigationAckSource) {
            return CWL("蓝牙图片：通道已就绪，但适配器未提供 ACK 解析能力；图片测试不可用。")
        }
        if (provider.protocolVersion == 10 || provider.protocolVersion == 20),
           !(provider is NiuBLEAuthorizedNavigationRetransmitAckSource) {
            return CWL("蓝牙图片：通道已就绪，但适配器未提供独立重传确认解析；不会发送。")
        }
        if provider.protocolVersion == 21 {
            return CWL("蓝牙图片：v2.1 通道与严格 ACK 已就绪；请确认仪表已进入图片导航，仍需手动发送。")
        }
        return CWL("蓝牙图片：通道与 ACK 已就绪；仍需手动发送。")
    }

    private func liveSessionStatusText(_ state: NiuLiveVehicleSessionState) -> String {
        if state.isAuthorized, windPhotoEnabled, let photoAuthorizationNotice { return CWL(photoAuthorizationNotice) }
        if presentationMode == .singleImageTest {
            switch state {
            case .idle: return CWL("正在准备连接…")
            case .requesting, .waitingToRetry: return CWL("正在验证车辆…")
            case .authorized: return CWL("车辆已授权")
            default: break
            }
        }
        switch state {
        case .idle:
            return CWL("尚未开始。本机已内置小牛 Kqi 适配器；缺少凭证、未安装适配器或适配器拒绝时会明确报告，不会回退到离线模拟或手动数据。")
        case .sdkMissing:
            return CWL("缺少 SDK 适配器：本构建未安装已授权的车辆 SDK，无法进行真实授权。这不代表车辆拒绝，也不会使用离线结果。")
        case .notReady:
            return CWL("当前不满足开始条件：") + liveSessionGate().guidance
        case .unavailable:
            return liveSessionController.lastRejection?.message
                ?? CWL("适配器不可用：SDK 拒绝当前连接或结果不匹配。")
        case .requesting(let attempt):
            return CWL("已通过实时适配器提交第 {1} 次语义授权请求，等待回复；超时会按上限重试。", [String(describing: (attempt))])
        case .waitingToRetry(let nextAttempt):
            return CWL("等待第 {1} 次重试（有界退避）；断开或停止会立即作废。", [String(describing: (nextAttempt))])
        case .authorized(let attempts, let capabilities):
            if capabilities.isEmpty {
                return CWL("已通过车辆认证（第 {1} 次尝试），但当前没有可用的 Wi-Fi 投影状态或受保护的导航控制模块。仅授权成功：蓝牙图片保持禁用，不会发送导航，也不会读取或显示地址。", [String(describing: (attempts))])
            }
            return CWL("已授权（第 {1} 次尝试）。能力：{2}。地址与图片仍需各自校验，授权不代表仪表已显示成功。", [String(describing: (attempts)), String(describing: (capabilities.title))])
        case .denied(let attempt):
            return CWL("车辆拒绝（第 {1} 次尝试后终止）。不会重试，也不会发布任何能力。", [String(describing: (attempt))])
        case .exhausted(let attempts):
            return CWL("尝试用尽（共 {1} 次），未获得授权。", [String(describing: (attempts))])
        case .cancelled:
            return CWL("已取消：本页发起的授权结果已作废，挂接的能力已解除。")
        case .expired:
            return CWL("会话已过期：设备、代次或适配器存活状态变化，旧结果已作废。")
        case .disconnected:
            return CWL("已断开或通知已停止：会话结束，旧结果已作废。")
        }
    }

    /// Manual, in-page read of a validated vehicle address. The value is only
    /// written to a label: never logged, persisted or exported. Liveness and the
    /// source generation are re-checked before and after the gate validation.
    private func readLiveSessionProjectionAddress() {
        if let adapter = liveHotspot, let coordinator = liveProjectionSource() as? NiuProjectionSessionCoordinator {
            let index = liveSessionModeControl.selectedSegmentIndex
            coordinator.invalidateNetworkSnapshot()
            coordinator.updateContext(mode: index == 1 ? .joinedNetwork : .phoneHotspot,
                                      localAddresses: ReceiverConfiguration.localIPv4Interfaces().map(\.address))
            liveSessionAddressLabel.text = CWL("正在读取仪表网络状态…")
            adapter.refreshNetworkStatus(generation: coordinator.projectionConnectionGeneration) { [weak self, weak coordinator] fresh in
                guard let self, let coordinator, self.liveProjectionSource() === coordinator,
                      self.liveSessionModeControl.selectedSegmentIndex == index else { return }
                if fresh { self.displayLiveProjectionAddress() }
                else { self.clearLiveValidatedAddress(message: CWL("未获得当前仪表的有效网络回执。")) }
            }
            return
        }
        displayLiveProjectionAddress()
    }

    private func displayLiveProjectionAddress() {
        guard let source = liveProjectionSource(),
              let boundContext = liveSessionController.context else {
            clearLiveValidatedAddress(
                message: CWL("车辆投影来源不可用或代次已变化，本页地址已失效。"))
            liveSessionAddressLabel.text = CWL("尚无已授权且代次一致的车辆投影状态来源，未读取地址。")
            return
        }
        let selectedModeIndex = liveSessionModeControl.selectedSegmentIndex
        let mode: NiuWifiLinkMode = selectedModeIndex == 1 ? .joinedNetwork : .phoneHotspot
        let generation = source.projectionConnectionGeneration
        let locals = ReceiverConfiguration.localIPv4Interfaces().map { $0.address }
        let result = NiuWiFiProjectionGate.validate(
            info: source.currentWiFiProjectionInfo(),
            providerReady: source.projectionInfoReady,
            generation: source.projectionConnectionGeneration,
            expectedGeneration: generation,
            mode: mode,
            localAddresses: locals
        )
        switch result {
        case .usable(let server):
            guard let rechecked = liveProjectionSource(),
                  let recheckedContext = liveSessionController.context,
                  ObjectIdentifier(rechecked as AnyObject)
                    == ObjectIdentifier(source as AnyObject),
                  recheckedContext == boundContext,
                  UInt64(rechecked.projectionConnectionGeneration)
                    == recheckedContext.connectionGeneration,
                  rechecked.projectionInfoReady,
                  liveSessionModeControl.selectedSegmentIndex == selectedModeIndex else {
                clearLiveValidatedAddress(
                    message: CWL("读取期间会话、方式或投影代次已变化，本次地址已丢弃。"))
                return
            }
            liveValidatedAddress = server
            liveSessionAddressLabel.text = CWL("已验证车辆地址（{1}）：{2}\n仅本屏显示；不写入日志、不保存、不导出。", [String(describing: (mode.title)), String(describing: (server))])
        case .rejected(let rejection):
            liveValidatedAddress = nil
            liveSessionAddressLabel.text = rejection.message
        }
    }

    private func updateVehicleAuthorizationScenarioButton() {
        let scenario = selectedVehicleAuthorizationScenario
        vehicleAuthorizationScenarioButton.setTitle(CWL("场景：{1} ▾", [String(describing: (scenario.title))]), for: .normal)
        let actions = NiuVehicleAuthorizationSimulationScenario.allCases.map { candidate in
            UIAction(title: CWL(candidate.title),
                     state: candidate == scenario ? .on : .off) { [weak self] _ in
                self?.selectVehicleAuthorizationScenario(candidate)
            }
        }
        vehicleAuthorizationScenarioButton.menu = UIMenu(title: CWL("选择离线场景"),
                                                         children: actions)
    }

    private func selectVehicleAuthorizationScenario(_ scenario: NiuVehicleAuthorizationSimulationScenario) {
        selectedVehicleAuthorizationScenario = scenario
        vehicleAuthorizationScenarioChanged()
    }

    private func vehicleAuthorizationScenarioChanged() {
        updateVehicleAuthorizationScenarioButton()
        let scenario = selectedVehicleAuthorizationScenario
        vehicleAuthorizationStatusLabel.text = CWL("已选择：{1}。尚未运行。", [String(describing: (scenario.title))])
        vehicleAuthorizationTraceTextView.text = CWL("尚未运行。选择场景后点击“运行离线场景”。")
    }

    private func runOfflineVehicleAuthorizationScenario() {
        let result = NiuVehicleAuthorizationSimulation.run(selectedVehicleAuthorizationScenario)
        var lines = [
            CWL("场景：{1}", [String(describing: (result.scenario.title))]),
            CWL("来源：离线模拟（不连接车辆）")
        ]
        for event in result.trace {
            lines.append("#\(event.sequence) t=\(String(format: "%.1f", event.virtualTime))s · 尝试 \(event.attempt) · \(Self.vehicleAuthorizationStateText(event.state)) / \(Self.vehicleAuthorizationReasonText(event.reason))")
            appendDiagnosticLog(.vehicleAuthorization(offline: event.offline,
                                                      state: event.state,
                                                      attempt: event.attempt,
                                                      reason: event.reason))
        }
        vehicleAuthorizationTraceTextView.text = lines.joined(separator: "\n")
        vehicleAuthorizationStatusLabel.text = vehicleAuthorizationResultText(result)
    }

    private func resetOfflineVehicleAuthorizationSimulation() {
        vehicleAuthorizationScenarioChanged()
        vehicleAuthorizationStatusLabel.text = CWL("离线模拟已重置；诊断日志和其他连接状态未改变。")
    }

    private func vehicleAuthorizationResultText(_ result: NiuVehicleAuthorizationSimulationResult) -> String {
        var text: String
        if let outcome = result.outcome {
            switch outcome {
            case .offlineSimulationSucceeded(let attempts):
                text = CWL("离线模拟成功 · 第 {1} 次尝试 · 未连接车辆，未获得真实授权、设备绑定或车辆能力。", [String(describing: (attempts))])
            case .liveAdapterAccepted(let attempts):
                text = CWL("已授权适配器语义接受 · 第 {1} 次尝试 · 未执行真实车辆认证。", [String(describing: (attempts))])
            }
        } else {
            switch result.phase {
            case .denied(let attempt):
                text = CWL("模拟车辆拒绝 · 第 {1} 次尝试后终止。", [String(describing: (attempt))])
            case .exhausted(let attempts):
                text = CWL("模拟尝试用尽 · 共 {1} 次，未成功。", [String(describing: (attempts))])
            case .cancelled:
                text = CWL("离线模拟已取消。")
            case .disconnected:
                text = CWL("已断开，旧结果作废。")
            case .unavailable:
                text = CWL("离线模拟不可用。")
            case .idle:
                text = CWL("离线模拟尚未开始。")
            case .requesting(let attempt):
                text = CWL("离线模拟等待第 {1} 次回复。", [String(describing: (attempt))])
            case .waitingToRetry(let nextAttempt):
                text = CWL("离线模拟等待第 {1} 次重试。", [String(describing: (nextAttempt))])
            case .completed:
                text = CWL("离线模拟结束。")
            }
        }
        if result.ignoredResponseCount > 0 {
            text += CWL(" 已丢弃 {1} 个过期或重复回复。", [String(describing: (result.ignoredResponseCount))])
        }
        return text
    }

    private static func vehicleAuthorizationStateText(_ state: NiuVehicleAuthorizationLogState) -> String {
        switch state {
        case .idle: return CWL("空闲")
        case .started: return CWL("开始")
        case .requesting: return CWL("请求中")
        case .waitingToRetry: return CWL("等待重试")
        case .completed: return CWL("完成")
        case .denied: return CWL("拒绝")
        case .exhausted: return CWL("尝试用尽")
        case .cancelled: return CWL("已取消")
        case .disconnected: return CWL("已断开")
        case .unavailable: return CWL("不可用")
        }
    }

    private static func vehicleAuthorizationReasonText(_ reason: NiuVehicleAuthorizationLogReason) -> String {
        switch reason {
        case .started: return CWL("开始流程")
        case .requestDispatched: return CWL("已发送语义请求")
        case .responseAccepted: return CWL("已接受回复")
        case .responseDenied: return CWL("车辆拒绝")
        case .responseTransient: return CWL("暂时失败")
        case .retryScheduled: return CWL("已安排重试")
        case .attemptTimedOut: return CWL("本次超时")
        case .attemptsExhausted: return CWL("尝试次数用尽")
        case .disconnected: return CWL("连接断开，结果作废")
        case .reconnected: return CWL("已用新连接代次重连")
        case .cancelled: return CWL("已取消")
        case .staleResponse: return CWL("已丢弃过期回复")
        case .duplicateResponse: return CWL("已丢弃重复回复")
        case .providerUnavailable: return CWL("无匹配的已授权适配器")
        case .savedCredentialUnavailable: return CWL("本机车辆凭据缺失或无法读取")
        case .credentialMismatch: return CWL("本机已保存车辆凭据与本次不符")
        case .peerMismatch: return CWL("本机车辆凭据已绑定其他设备")
        case .bindingSaveFailed: return CWL("本机保存车辆绑定失败")
        }
    }

    private func labeledField(_ title: String, _ field: UITextField) -> UIStackView {
        let label = UILabel()
        label.text = title
        label.font = .preferredFont(forTextStyle: .subheadline)
        label.numberOfLines = 0
        let row = UIStackView(arrangedSubviews: [label, field])
        row.axis = .horizontal
        row.spacing = 8
        row.alignment = .center
        return row
    }

    private func setStatus(_ text: String) {
        statusLabel.text = text
        onProjectionChange?()
    }

    private func setScanButtonTitle(_ text: String) {
        guard presentationMode == .bluetoothManagement else {
            scanButton.setTitle(text, for: .normal)
            return
        }
        scanButton.configuration?.title = isScanning ? CWL("扫描中…") : CWL("重新扫描")
        scanButton.configuration?.showsActivityIndicator = isScanning
    }

    // MARK: - Scan lifecycle

    private func startScanRequested() {
        isDisposed = false
        guard connectedPeripheral == nil, connectingPeripheral == nil else { return }
        pendingScanRequest = true
        if central == nil {
            central = CBCentralManager(delegate: self, queue: .main,
                                       options: [CBCentralManagerOptionShowPowerAlertKey: true])
            setStatus(CWL("正在检查蓝牙状态…"))
            return
        }
        if central?.state == .poweredOn {
            beginScan()
        } else {
            updateForCurrentState(statusPrefix: nil)
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        updateForCurrentState(statusPrefix: nil)
    }

    private func logCentralStateIfChanged(_ state: CBManagerState) {
        guard state != lastLoggedCentralState else { return }
        lastLoggedCentralState = state
        let message: String
        switch state {
        case .poweredOn: message = CWL("蓝牙可用")
        case .poweredOff: message = CWL("蓝牙已关闭")
        case .unauthorized: message = CWL("蓝牙权限未授权")
        case .unsupported: message = CWL("蓝牙不支持")
        case .resetting: message = CWL("蓝牙正在重置")
        case .unknown: message = CWL("蓝牙状态未知")
        @unknown default: message = CWL("蓝牙状态不可用")
        }
        appendDiagnosticLog(.photoStage(message))
    }

    private func updateForCurrentState(statusPrefix: String?) {
        guard let central else { return }
        logCentralStateIfChanged(central.state)
        switch central.state {
        case .poweredOn:
            scanButton.isEnabled = connectedPeripheral == nil && connectingPeripheral == nil
            if pendingScanRequest {
                beginScan()
            } else if statusPrefix != nil {
                setStatus(statusPrefix!)
            } else if connectedPeripheral == nil, connectingPeripheral == nil {
                setStatus(CWL("蓝牙可用。点击“扫描附近蓝牙设备”开始。"))
            }
        case .poweredOff:
            scanButton.isEnabled = false
            pendingScanRequest = false
            if presentationMode == .networkProvisioning, let state = provisioningGate?.bluetoothUnavailable() {
                reportProvisioningState(state)
            }
            resetAfterRadioLoss()
            setStatus(CWL("蓝牙已关闭，请在系统设置中打开蓝牙。"))
        case .unauthorized:
            scanButton.isEnabled = false
            pendingScanRequest = false
            if presentationMode == .networkProvisioning, let state = provisioningGate?.bluetoothUnavailable() {
                reportProvisioningState(state)
            }
            resetAfterRadioLoss()
            setStatus(CWL("蓝牙权限被拒绝。请在系统设置中允许 CarWithin 使用蓝牙。"))
        case .unsupported:
            scanButton.isEnabled = false
            pendingScanRequest = false
            if presentationMode == .networkProvisioning, let state = provisioningGate?.bluetoothUnavailable() {
                reportProvisioningState(state)
            }
            resetAfterRadioLoss()
            setStatus(CWL("此设备不支持蓝牙。"))
        case .resetting:
            scanButton.isEnabled = false
            pendingScanRequest = false
            resetAfterRadioLoss()
            setStatus(CWL("蓝牙正在重置，请稍后重试。"))
        case .unknown:
            scanButton.isEnabled = false
            setStatus(CWL("正在检查蓝牙状态…"))
        @unknown default:
            scanButton.isEnabled = false
            setStatus(CWL("蓝牙状态不可用。"))
        }
    }

    private func beginScan() {
        guard let central, central.state == .poweredOn else { return }
        pendingScanRequest = false
        guard connectedPeripheral == nil, connectingPeripheral == nil else { return }
        clearDevices()
        if !managesBluetoothPresets {
            devicesStack.addArrangedSubview(makePlaceholder(CWL("正在扫描附近设备…")))
        }
        activeScanDeviceLimit = settings.maximumDevices
        let duration = TimeInterval(settings.scanDurationSeconds)
        isScanning = true
        scanButton.isEnabled = false
        setScanButtonTitle(CWL("正在扫描…"))
        setStatus(managesBluetoothPresets ? CWL("正在查找附近蓝牙设备（名称不用于识别车辆）…") :
            CWL("正在扫描附近全部蓝牙设备（不限名称），最多显示 {1} 个，约 {2} 秒后自动停止。", [String(describing: (activeScanDeviceLimit)), String(describing: (Int(duration)))]))
        if let target = scanTarget {
            setStatus(CWL("正在查找预设仪表：") + target.name)
            recordConnection("蓝牙投屏：开始查找预设仪表")
        } else { recordConnection("蓝牙投屏：开始扫描") }
        central.scanForPeripherals(withServices: nil,
                                   options: [CBCentralManagerScanOptionAllowDuplicatesKey: managesBluetoothPresets])
        scanWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isScanning else { return }
            self.stopScan()
            if self.discoveredOrder.isEmpty {
                self.clear(self.devicesStack)
                self.devicesStack.addArrangedSubview(self.makePlaceholder(CWL("未发现设备。")))
            }
            if self.scanTarget != nil {
                self.scanTarget = nil
                if self.presentationMode == .networkProvisioning {
                    guard let gate = self.provisioningGate, gate.isActive else { return }
                    gate.fail(CWL("未在扫描时限内找到已选择的蓝牙仪表，未连接其他设备，也未发送密码。"), reason: .notConnected)
                    self.reportProvisioningState(gate.state)
                    self.recordConnection("配网自动授权：未找到所选预设仪表")
                    return
                }
                self.setStatus(self.presentationMode == .singleImageTest ? CWL("未找到预设仪表，请检查车辆蓝牙后重新打开测试。") :
                    CWL("未找到预设仪表。请检查车辆蓝牙，重新扫描或手动选择设备。"))
                self.recordConnection("蓝牙投屏：未找到预设仪表")
                return
            }
            self.setStatus(self.managesBluetoothPresets ? CWL("扫描结束，点按设备即可保存。") :
                CWL("扫描已结束（约 {1} 秒）。可重新扫描或选择设备。", [String(describing: (Int(duration)))]))
        }
        scanWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }

    private func clearDevices() {
        discoveredOrder.removeAll()
        discoveredPeripherals.removeAll()
        discoveredNames.removeAll()
        discoveredRSSI.removeAll()
        clear(devicesStack)
    }

    private func stopScan() {
        scanWorkItem?.cancel()
        scanWorkItem = nil
        if isScanning {
            central?.stopScan()
            isScanning = false
            appendDiagnosticLog(.photoStage("蓝牙扫描已停止"))
        }
        setScanButtonTitle(CWL("重新扫描附近蓝牙设备"))
        scanButton.isEnabled = central?.state == .poweredOn
            && connectedPeripheral == nil && connectingPeripheral == nil
    }

    func centralManager(_ central: CBCentralManager,
                        didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any],
                        rssi RSSI: NSNumber) {
        guard isScanning, !isDisposed else { return }
        let id = peripheral.identifier
        if presentationMode == .networkProvisioning {
            let summary = NiuKqiCredentialVault.shared.projectionSummary()
            guard let target = scanTarget,
                  target.digest == NiuLocalDashboardProfile.hashIdentifier(id.uuidString),
                  let gate = provisioningGate,
                  gate.targetDiscovered(peerDigest: target.digest,
                                        selectedPresetDigest: NiuBLEPreset.selected?.digest) else { return }
            let boundMatches = summary?.boundPeerDigest == nil || summary?.boundPeerDigest == target.digest
            guard summary?.label == gate.accountVehicle, boundMatches,
                  NiuKqiCredentialVault.shared.current(for: id) != nil else {
                gate.fail(CWL("小牛账户车辆、车辆凭据或精确绑定目标与所选蓝牙仪表不匹配，未连接或发送密码。"), reason: .vehicleMismatch)
                reportProvisioningState(gate.state)
                return
            }
            scanTarget = nil
            recordConnection("配网自动授权：匹配所选预设，正在连接")
            connect(peripheral)
            return
        }
        if let target = scanTarget, target.digest == NiuLocalDashboardProfile.hashIdentifier(id.uuidString),
           target.digest == NiuBLEPreset.selected?.digest {
            scanTarget = nil
            if presentationMode == .singleImageTest && NiuKqiCredentialVault.shared.current(for: id) == nil {
                stopScan()
                setStatus(CWL("预设仪表与车辆凭据不匹配，请检查蓝牙预设和小牛账户。"))
                return
            }
            if presentationMode == .wheelAuxiliary {
                let bound = NiuKqiCredentialVault.shared.boundPeerDigest()
                guard NiuKqiCredentialVault.shared.current(for: id) != nil,
                      bound == nil || bound == target.digest else {
                    stopScan()
                    setStatus(CWL("预设仪表与车辆凭据不匹配，未启动魔术轮辅助连接。"))
                    return
                }
            }
            recordConnection("蓝牙投屏：匹配预设，正在连接")
            connect(peripheral)
            if presentationMode == .projectionExperiment, connectingPeripheral === peripheral,
               NiuKqiCredentialVault.shared.current(for: id) != nil {
                presetImageAuthorizationEpoch = connectionEpoch
            }
            return
        }
        if presentationMode == .singleImageTest { return }
        let advertised = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let preferredName = NiuBLEDiscoveryPolicy.preferredName(
            peripheralName: peripheral.name, advertisedName: advertised,
            learnedName: discoveredNames[id], preferNIULink: managesBluetoothPresets)
        let name = preferredName ?? CWL("未命名设备")
        var shouldRebuild = false
        if discoveredPeripherals[id] == nil {
            if discoveredOrder.count >= maximumDevices {
                let selectedDigest = NiuBLEPreset.selected?.digest
                let boundDigest: String? =
                    (NiuKqiCredentialVault.shared.projectionSummary()?.boundPeerDigest)
                        .flatMap { $0.isEmpty ? nil : $0 }
                let incomingDigest = NiuLocalDashboardProfile.hashIdentifier(id.uuidString)
                let incomingProtected = incomingDigest == selectedDigest || incomingDigest == boundDigest
                // Exact current-vehicle or explicit-selection identity reserves a
                // slot regardless of advertised name; never identify by name or RSSI.
                guard incomingProtected || managesBluetoothPresets else { return }
                let candidates = discoveredOrder.filter { candidate in
                    let digest = NiuLocalDashboardProfile.hashIdentifier(candidate.uuidString)
                    return digest != selectedDigest && digest != boundDigest
                }
                let victim: UUID?
                if managesBluetoothPresets {
                    let index = NiuBLEDiscoveryPolicy.evictionVictimIndex(
                        candidateNames: candidates.map { discoveredNames[$0] },
                        incomingProtected: incomingProtected,
                        incomingIsNIULink: NiuBLEDiscoveryPolicy.isNIULinkName(name))
                    victim = index.map { candidates[$0] }
                } else {
                    victim = candidates.last
                }
                guard let old = victim, let index = discoveredOrder.firstIndex(of: old) else { return }
                discoveredOrder.remove(at: index)
                discoveredPeripherals[old] = nil
                discoveredNames[old] = nil
                discoveredRSSI[old] = nil
            }
            discoveredOrder.append(id)
            discoveredPeripherals[id] = peripheral
            discoveredNames[id] = name
            discoveredRSSI[id] = RSSI.intValue
            shouldRebuild = true
        } else {
            let oldName = discoveredNames[id]
            let oldRSSI = discoveredRSSI[id]
            discoveredNames[id] = name
            if RSSI.intValue != 127 {
                discoveredRSSI[id] = RSSI.intValue
            }
            let nameChanged = discoveredNames[id] != oldName
            let rssiChanged = discoveredRSSI[id] != oldRSSI
            shouldRebuild = nameChanged || (!managesBluetoothPresets && rssiChanged)
        }
        if shouldRebuild {
            rebuildDevices()
        }
    }

    private func rebuildDevices() {
        clear(devicesStack)
        guard !discoveredOrder.isEmpty else {
            devicesStack.addArrangedSubview(makePlaceholder(CWL("尚未发现设备。设备名称未知时显示“未命名设备”。")))
            return
        }
        let order = Dictionary(uniqueKeysWithValues: discoveredOrder.enumerated().map { ($1, $0) })
        let priority = presetGroup()
        let link = presetGroup()
        let others = presetGroup()
        let selected = managesBluetoothPresets ? NiuBLEPreset.selected?.digest : nil
        let vehicle = presetVehicleIdentity()
        let sorted = discoveredOrder.sorted { lhs, rhs in
            if managesBluetoothPresets {
                let leftDigest = NiuLocalDashboardProfile.hashIdentifier(lhs.uuidString)
                let rightDigest = NiuLocalDashboardProfile.hashIdentifier(rhs.uuidString)
                let leftKind = NiuPresetTargetPolicy.match(presetName: discoveredNames[lhs] ?? "",
                                                           digest: leftDigest, vehicle: vehicle?.identity)
                let rightKind = NiuPresetTargetPolicy.match(presetName: discoveredNames[rhs] ?? "",
                                                            digest: rightDigest, vehicle: vehicle?.identity)
                let leftRank = NiuBLEDiscoveryPolicy.sectionRank(
                    isPriority: leftKind == .currentVehicleBound || leftDigest == selected,
                    isNIULink: NiuBLEDiscoveryPolicy.isNIULinkName(discoveredNames[lhs]))
                let rightRank = NiuBLEDiscoveryPolicy.sectionRank(
                    isPriority: rightKind == .currentVehicleBound || rightDigest == selected,
                    isNIULink: NiuBLEDiscoveryPolicy.isNIULinkName(discoveredNames[rhs]))
                if leftRank != rightRank { return leftRank < rightRank }
                return (order[lhs] ?? 0) < (order[rhs] ?? 0)
            }
            let leftRemembered = localProfile?.matches(identifier: lhs.uuidString) ?? false
            let rightRemembered = localProfile?.matches(identifier: rhs.uuidString) ?? false
            if leftRemembered != rightRemembered { return leftRemembered }
            return (order[lhs] ?? 0) < (order[rhs] ?? 0)
        }
        for id in sorted {
            guard let peripheral = discoveredPeripherals[id] else { continue }
            let name = discoveredNames[id] ?? CWL("未命名设备")
            let shortID = String(id.uuidString.prefix(8))
            let digest = NiuLocalDashboardProfile.hashIdentifier(id.uuidString)
            let kind = NiuPresetTargetPolicy.match(presetName: name, digest: digest, vehicle: vehicle?.identity)
            let rssi = discoveredRSSI[id]
            let rssiText = (rssi == nil || rssi == 127) ? CWL("RSSI 未知") : "RSSI \(rssi!) dBm"
            var title = "\(name)\n\(shortID) · \(rssiText)"
            let boundConflict = NiuPresetTargetPolicy.isBoundConflict(digest: digest, vehicle: vehicle?.identity)
            if kind == .currentVehicleBound {
                title += "\n" + CWL("当前车辆 · 已验证")
            } else if boundConflict {
                title += "\n" + CWL("与当前车辆绑定不一致")
            } else if kind == .sameNameUnverified {
                title += "\n" + CWL("同名待验证")
            }
            if localProfile?.matches(identifier: id.uuidString) == true {
                title += CWL("\n已记住 · 点按重连")
            }
            let button: UIButton
            if managesBluetoothPresets {
                let active = selected == digest
                let signal = rssi.flatMap { $0 == 127 ? nil : " · \($0) dBm" } ?? ""
                var detailParts: [String] = ["…\(shortID.suffix(4))" + signal]
                if kind == .currentVehicleBound {
                    detailParts.append(CWL("当前车辆 · 已验证"))
                    detailParts.append(active ? CWL("已选") : CWL("未选"))
                    if let vehicle {
                        detailParts.append("\n" + presetCapabilityTags(vehicle.identity, summary: vehicle.summary))
                    }
                } else if boundConflict {
                    detailParts.append(CWL("与当前车辆绑定不一致"))
                } else if kind == .sameNameUnverified {
                    detailParts.append(CWL("同名待验证"))
                } else if active {
                    detailParts.append(CWL("已选"))
                }
                let targetGroup: UIStackView
                if kind == .currentVehicleBound || active {
                    targetGroup = priority
                } else if NiuBLEDiscoveryPolicy.isNIULinkName(name) {
                    targetGroup = link
                } else {
                    targetGroup = others
                }
                button = presetRow(name, detail: detailParts.joined(separator: " · "), active: active,
                                   in: targetGroup)
            } else {
                button = makeRowButton(title)
            }
            button.addAction(UIAction { [weak self] _ in
                guard let self else { return }
                if self.managesBluetoothPresets {
                    let presetName = NiuBLEPresetSaveNamePolicy.name(
                        advertisedName: name,
                        accountVehicleLabel: vehicle?.summary.label,
                        preferAccountSummary: self.settings.preferAccountSummaryOnScanSave,
                        isCurrentVehicleBound: kind == .currentVehicleBound
                    )
                    let preset = NiuBLEPreset(name: presetName, digest: digest)
                    let boundConflict = NiuPresetTargetPolicy.isBoundConflict(digest: digest,
                                                                              vehicle: vehicle?.identity)
                    let message: String
                    if boundConflict {
                        message = CWL("此设备与当前车辆已绑定的设备摘要不一致。不会切换车辆、替换凭据或使用当前车辆凭据；仅在你手动确认后保存为自己的仪表预设。")
                    } else if kind == .sameNameUnverified {
                        message = CWL("此设备仅与当前车辆蓝牙同名，尚未验证。仅保存自己的仪表。下次启动蓝牙投屏时将尝试自动连接此设备。")
                    } else {
                        message = CWL("仅保存自己的仪表。下次启动蓝牙投屏时将尝试自动连接此设备。")
                    }
                    let alert = UIAlertController(title: presetName, message: message, preferredStyle: .alert)
                    alert.addAction(UIAlertAction(title: CWL("保存并自动连接"), style: .default) { [weak self] _ in
                        self?.persistObservedProtocolIfConnected(for: digest)
                        self?.stopScan()
                        preset.save()
                        self?.presetsChanged()
                        self?.setStatus(CWL("已保存蓝牙预设。"))
                    })
                    alert.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
                    self.present(alert, animated: true)
                } else {
                    self.scanTarget = nil
                    self.connect(peripheral)
                }
            }, for: .touchUpInside)
            if !managesBluetoothPresets { devicesStack.addArrangedSubview(button) }
        }
        if !priority.arrangedSubviews.isEmpty {
            devicesStack.addArrangedSubview(makeSection(title: CWL("当前车辆 / 已选"), views: [priority]))
        }
        if !link.arrangedSubviews.isEmpty {
            devicesStack.addArrangedSubview(makeSection(title: "NIU Link", views: [link]))
        }
        if !others.arrangedSubviews.isEmpty {
            devicesStack.addArrangedSubview(makeSection(title: CWL("其他设备（名称与 RSSI 不用于识别车辆）"), views: [others]))
        }
    }

    // MARK: - Connection lifecycle

    /// The two v21 provisioning paths share GATT discovery, ticket checks and
    /// authorization. Only the phone hotspot branch transmits credentials.
    private var isPhoneHotspotCompatibilityProvisioning: Bool {
        guard presentationMode == .networkProvisioning,
              let gate = provisioningGate else { return false }
        let settings = NiuVideoSettings.load()
        let mode = NiuWifiLinkSettings.load().mode
        guard gate.mode == mode else { return false }
        if mode == .instrumentWiFi {
            return settings.model == NiuModelStore.load() && NiuDashboardAP.selected()
        }
        return mode == .phoneHotspot &&
            NiuPhoneHotspotCompatibility.applies(model: settings.model, mode: mode)
    }

    private func resetFXProTicketState() {
        fxProTicketReadWorkItem?.cancel()
        fxProTicketReadWorkItem = nil
        fxProTicketTimeoutWorkItem?.cancel()
        fxProTicketTimeoutWorkItem = nil
        fxProTicketCharacteristic = nil
        fxProTicketTracker.reset()
        phoneHotspotDiscoveryModel = nil
        phoneHotspotDiscoveryPreset = nil
        phoneHotspotDiscoveryMode = nil
    }

    private func resetFXProDiscoveryState() {
        resetFXProTicketState()
        fxProDiscoveryActive = false
        loggedFXProWriteMode = false
        fxProDiscoveryPendingServices.removeAll()
        fxProDiscoveredByService.removeAll()
    }

    private func phoneHotspotDiscoveryStillCurrent() -> Bool {
        let settings = NiuVideoSettings.load()
        let mode = NiuWifiLinkSettings.load().mode
        return isPhoneHotspotCompatibilityProvisioning && mode == phoneHotspotDiscoveryMode &&
            settings.model == phoneHotspotDiscoveryModel &&
            NiuModelStore.load() == phoneHotspotDiscoveryModel &&
            settings.preset == phoneHotspotDiscoveryPreset
    }

    private func updateNIUDetection(_ match: NiuBluetoothServiceMatch?) {
        let versionChanged = inferredProtocolVersion != match?.protocolVersion
        if let match, let peripheral = connectedPeripheral, peripheral.state == .connected {
            let digest = NiuLocalDashboardProfile.hashIdentifier(peripheral.identifier.uuidString)
            if NiuBLEPreset.all.contains(where: { $0.digest == digest }) {
                let previous = NiuBLEPresetMetadata.lastProtocol(for: digest)
                if NiuBLEPresetMetadata.recordGattProtocol(match.protocolVersion, for: digest),
                   previous != match.protocolVersion, isViewLoaded {
                    refreshPresets()
                }
            }
        }
        resetNotificationState(disable: true)
        niuMatch = match
        inferredProtocolVersion = match?.protocolVersion
        characteristicPairStatus = .notChecked
        roleResolution = .notChecked
        notifyCharacteristic = nil
        transmitCharacteristic = nil
        updateNIUSummary()
        updateNotificationUI()
        updateLocalDashboardUI()
        if versionChanged {
            if versionMismatchPromptPresented || selectionVersionMismatchPromptPresented ||
                pendingVersionMismatchContinuation != nil {
                cancelVersionMismatchPrompt()
                if livePhotoID != nil || imagePreparationID != nil || authorizedIntegration.isTransferActive {
                    stopImageTransfer()
                    imageStatusLabel.text = CWL("仪表蓝牙版本已变化，已停止本次发送，请重新启动。")
                    updateImageTransferControls(preserveStatus: true)
                }
            }
            buildOfflinePreview()
        }
    }

    private func updateNIUSummary() {
        guard let match = niuMatch else {
            niuSummaryLabel.text = CWL("未识别到小牛服务。")
            return
        }
        let pair: String
        switch characteristicPairStatus {
        case .notChecked: pair = CWL("配套特征还未检查")
        case .complete: pair = CWL("已找到配套特征")
        case .missing: pair = CWL("缺少配套特征")
        }
        let roleText: String
        switch roleResolution {
        case .notChecked:
            roleText = CWL("通知/TX 角色未检查")
        case .unavailable(let failure):
            roleText = CWL("通知/TX 角色不可用：{1}", [String(describing: (failure.guidance))])
        case .resolved(let roles):
            let transmit: String
            if roles.transmitSupportsWrite {
                transmit = CWL("支持有响应写入")
            } else if roles.transmitSupportsWriteWithoutResponse {
                transmit = CWL("仅支持无响应写入")
            } else {
                transmit = CWL("无写入属性")
            }
            roleText = CWL("通知特征 ✓ · TX 特征 ✓（{1}）", [String(describing: (transmit))])
        }
        let controller = NiuBLEControllerStateMapping.state(
            for: controllerPhase,
            authorizedSessionReady: liveSessionController.state.isAuthorized)
        let sessionText = liveSessionController.state.isAuthorized
            ? CWL("业务会话：已由本页 SDK 适配器授权")
            : CWL("业务会话未接入（未授权）")
        niuSummaryLabel.text = CWL("服务 {1}\n协议版本 {2}（按服务推断）· {3}\n{4}\n控制器：{5} · {6}；通知开启不代表业务就绪", [String(describing: (match.serviceUUID)), String(describing: (match.protocolVersion)), String(describing: (pair)), String(describing: (roleText)), String(describing: (controller.title)), String(describing: (sessionText))])
    }

    private func clearNIUDetection() {
        updateNIUDetection(nil)
    }

    private func updateNIUPairStatus(for service: CBService) {
        guard let match = niuMatch,
              service.uuid.uuidString.lowercased() == match.serviceUUID.lowercased() else { return }
        characteristicPairStatus = NiuBluetoothServiceIdentifier.pairStatus(
            for: match,
            characteristicUUIDs: characteristics.map { $0.uuid.uuidString }
        )
        updateNIUSummary()
        updateLocalDashboardUI()
    }

    // MARK: - Opt-in notifications (receive only)

    private func notificationButtonTapped() {
        // The configuration test owns the subscription while it runs; it must not
        // be stopped or restarted manually in the middle.
        guard notificationTestPhase == .idle else { return }
        switch notificationPhase {
        case .listening:
            stopNotifications()
        case .off, .stopped, .timedOut, .error:
            startNotifications()
        case .subscribing, .stopping:
            break
        }
    }

    private func startNotifications() {
        guard !isDisposed else { return }
        switch notificationPhase {
        case .off, .stopped, .timedOut, .error(_):
            break
        case .subscribing, .listening, .stopping:
            return
        }
        guard let peripheral = connectedPeripheral,
              peripheral.state == .connected,
              let characteristic = notifyCharacteristic,
              roleResolution.roles != nil,
              characteristic.properties.contains(.notify)
                || (isPhoneHotspotCompatibilityProvisioning
                    && characteristic.properties.contains(.indicate)) else {
            updateNotificationUI()
            return
        }
        invalidateNavigationTransport()
        notificationRequestGeneration += 1
        let generation = notificationRequestGeneration
        let epoch = connectionEpoch
        notificationEpoch = epoch
        notificationPacketCount = 0
        notificationByteCount = 0
        notificationListeningMarker = nil
        notificationPhase = .subscribing
        notificationRequestedAt = Date()
        appendDiagnosticLog(.notificationRequest(enable: true))
        updateNotificationUI()
        setStatus(presentationMode == .singleImageTest ? CWL("正在准备仪表回执…") :
            CWL("正在请求开启通知…（仅接收，不写入；业务会话仍未接入）"))
        peripheral.setNotifyValue(true, for: characteristic)
        scheduleNotificationTimeout(generation: generation,
                                    epoch: epoch,
                                    peripheral: peripheral,
                                    characteristic: characteristic)
    }

    private func stopNotifications() {
        guard let peripheral = connectedPeripheral,
              let characteristic = notifyCharacteristic else {
            resetNotificationState(disable: false)
            return
        }
        invalidateNavigationTransport()
        notificationRequestGeneration += 1
        let generation = notificationRequestGeneration
        let epoch = connectionEpoch
        notificationEpoch = epoch
        notificationListeningMarker = nil
        notificationPhase = .stopping
        notificationRequestedAt = Date()
        appendDiagnosticLog(.notificationRequest(enable: false))
        if notificationTestPhase == .observing {
            // A manual stop during the observation window ends the sample early.
            notificationTestObservedPackets = notificationPacketCount
            notificationTestObservedBytes = notificationByteCount
            notificationTestPhase = .stopping
        }
        updateNotificationUI()
        guard peripheral.state == .connected, characteristic.isNotifying else {
            notificationWorkItem?.cancel()
            notificationWorkItem = nil
            notificationPhase = .stopped
            notificationPacketCount = 0
            notificationByteCount = 0
            if notificationTestPhase == .stopping {
                finishNotificationTest(.failed,
                                       packets: notificationTestObservedPackets,
                                       bytes: notificationTestObservedBytes,
                                       detail: CWL("设备已断开或不再处于订阅状态，无法确认取消订阅，测试未通过。"))
            }
            updateNotificationUI()
            return
        }
        peripheral.setNotifyValue(false, for: characteristic)
        scheduleNotificationTimeout(generation: generation,
                                    epoch: epoch,
                                    peripheral: peripheral,
                                    characteristic: characteristic)
    }

    private func scheduleNotificationTimeout(generation: Int,
                                             epoch: Int,
                                             peripheral: CBPeripheral,
                                             characteristic: CBCharacteristic) {
        notificationWorkItem?.cancel()
        let timeout = TimeInterval(max(3, settings.discoveryTimeoutSeconds))
        let work = DispatchWorkItem { [weak self, weak peripheral] in
            guard let self, let peripheral, !self.isDisposed,
                  self.connectionEpoch == epoch,
                  self.connectedPeripheral === peripheral,
                  self.notifyCharacteristic === characteristic,
                  self.notificationRequestGeneration == generation else { return }
            self.notificationWorkItem = nil
            switch self.notificationPhase {
            case .subscribing, .stopping:
                let enabling = self.notificationPhase == .subscribing
                let elapsed = self.consumeNotificationRequestElapsed()
                self.notificationPhase = .timedOut
                self.notificationPacketCount = 0
                self.notificationByteCount = 0
                self.notificationRequestGeneration += 1
                self.appendDiagnosticLog(.notificationTimedOut(enable: enabling,
                                                               elapsedMilliseconds: elapsed))
                self.finishNotificationTest(.timedOut,
                                            packets: self.notificationTestObservedPackets,
                                            bytes: self.notificationTestObservedBytes,
                                            detail: CWL("通知操作超时，已断开并清理连接。"))
                self.cancelSampleWriteTest(detail: CWL("通知操作超时，已停止后续写入。"))
                if peripheral.state == .connected, characteristic.isNotifying {
                    peripheral.setNotifyValue(false, for: characteristic)
                }
                if self.presentationMode == .networkProvisioning, let gate = self.provisioningGate, gate.isActive {
                    gate.fail(CWL("开启通知超时，未继续授权或发送密码。"), reason: .notificationsNotReady)
                    self.reportProvisioningState(gate.state)
                }
                self.setStatus(CWL("通知操作超时，已断开并清理连接，不会重试旧特征。"))
                self.central?.cancelPeripheralConnection(peripheral)
                self.finishConnectionState(reason: 1)
            default:
                break
            }
        }
        notificationWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: work)
    }

    private func resetNotificationState(disable: Bool) {
        invalidateHotspotContinuity()
        resetFXProTicketState()
        if pendingNetwork != nil || pendingFXChallengeWrite {
            abandonPendingNetwork()
        }
        if instructionPending != nil {
            finishInstruction(.failed(CWL("连接已断开或通知已重置")))
        }
        if kqiAuth != nil {
            finishKqiAuth(.failed(CWL("连接已断开或通知已重置")), failureOutcome: .disconnected)
        }
        notificationListeningMarker = nil
        if notificationTestPhase != .idle {
            finishNotificationTest(.cancelled,
                                   packets: notificationTestObservedPackets,
                                   bytes: notificationTestObservedBytes,
                                   detail: CWL("通知状态已复位（断开、进入后台或服务变化），测试未完成。"))
        }
        cancelSampleWriteTest(detail: CWL("通知状态已复位（断开、进入后台或服务变化），已停止后续写入。"))
        invalidateNavigationTransport()
        notificationWorkItem?.cancel()
        notificationWorkItem = nil
        notificationRequestGeneration += 1
        if disable,
           let peripheral = connectedPeripheral,
           peripheral.state == .connected,
           let characteristic = notifyCharacteristic,
           characteristic.isNotifying {
            peripheral.setNotifyValue(false, for: characteristic)
        }
        notificationPhase = .off
        notificationPacketCount = 0
        notificationByteCount = 0
        notifyCharacteristic = nil
        transmitCharacteristic = nil
        // A live authorized session depends on this notification binding; it ends
        // here and its capabilities are detached exactly once.
        liveSessionController.connectionLost()
        liveSessionTickWorkItem?.cancel()
        liveSessionTickWorkItem = nil
        applyLiveSessionState()
        updateNotificationUI()
        updateWheelCaptureLiveStatus()
    }

    private func updateNotificationUI() {
        guard isViewLoaded else { return }
        let hasRoles = roleResolution.roles != nil
        notificationButton.isHidden = !hasRoles
        let isBusy: Bool
        switch notificationPhase {
        case .subscribing, .stopping:
            isBusy = true
        default:
            isBusy = false
        }
        notificationButton.isEnabled = hasRoles && connectedPeripheral != nil && !isDisposed && !isBusy
            && notificationTestPhase == .idle
        notificationTestButton.isHidden = !hasRoles
        sampleWriteButton.isHidden = !hasRoles
        switch notificationPhase {
        case .listening:
            notificationButton.setTitle(CWL("停止通知"), for: .normal)
        default:
            notificationButton.setTitle(CWL("开启通知"), for: .normal)
        }
        notificationTestButton.setTitle(notificationTestPhase == .idle
                                            ? CWL("仪表通知配置测试")
                                            : CWL("通知配置测试进行中…"),
                                        for: .normal)
        if notificationPhase == .listening || notificationPhase == .subscribing || notificationPhase == .stopping {
            notificationTestButton.isEnabled = false
        } else {
            notificationTestButton.isEnabled = hasRoles && connectedPeripheral != nil && !isDisposed
        }
        notificationStatusLabel.text = notificationStatusText()
        updateDiagnosticToolControls()
    }

    /// Never claim "未接入" while a real live authorization session exists.
    private var authorizedBusinessSessionText: String {
        liveSessionController.state.isAuthorized
            ? CWL("业务会话：已由本页 SDK 适配器授权。")
            : CWL("业务会话未接入（未授权）。")
    }

    private func notificationStatusText() -> String {
        switch notificationPhase {
        case .off:
            if roleResolution.roles != nil {
                return CWL("通知尚未开启。可手动开启接收。")
                    + authorizedBusinessSessionText
            }
            if case .unavailable(let failure) = roleResolution {
                return CWL("通知不可用：{1} 仅显示，不写入。", [String(describing: (failure.guidance))])
            }
            return CWL("尚未发现可订阅的小牛通知特征。默认关闭；仅精确匹配服务与特征后才可开启。")
        case .subscribing:
            return CWL("正在请求开启通知…（仅接收，不写入）") + authorizedBusinessSessionText
        case .listening:
            return CWL("通知已开启 · 已接收 {1} 包 / {2} 字节 · 仅计数，不显示内容或设备标识。", [String(describing: (notificationPacketCount)), String(describing: (notificationByteCount))])
                + authorizedBusinessSessionText
        case .stopping:
            return CWL("正在停止通知…（停止期间的旧回调不再计数）")
        case .stopped:
            return CWL("通知已停止。可重新开启。") + authorizedBusinessSessionText
        case .timedOut:
            return CWL("通知操作超时，已复位。") + authorizedBusinessSessionText
        case .error(let detail):
            return CWL("通知错误：{1}。已复位；", [String(describing: (detail))]) + authorizedBusinessSessionText
        }
    }

    private func failNotificationState(_ detail: String) {
        if presentationMode == .networkProvisioning, let gate = provisioningGate, gate.isActive {
            gate.fail(CWL("开启通知失败，未继续授权或发送密码。"), reason: .notificationsNotReady)
            reportProvisioningState(gate.state)
        }
        notificationWorkItem?.cancel()
        notificationWorkItem = nil
        notificationRequestGeneration += 1
        if notificationTestPhase != .idle {
            finishNotificationTest(.failed,
                                   packets: notificationPacketCount,
                                   bytes: notificationByteCount,
                                   detail: CWL("通知状态失败，已断开并复位。"))
        }
        cancelSampleWriteTest(detail: CWL("通知状态失败，已停止后续写入。"))
        notificationPacketCount = 0
        notificationByteCount = 0
        invalidateNavigationTransport()
        if let peripheral = connectedPeripheral,
           peripheral.state == .connected,
           let characteristic = notifyCharacteristic,
           characteristic.isNotifying {
            // Keep the live handle until the connection is torn down instead of
            // dropping it while the radio may still be subscribed.
            notificationPhase = .error(detail)
            updateWheelCaptureLiveStatus()
            setStatus(CWL("通知状态失败：{1}。正在断开并复位；业务会话仍未接入。", [String(describing: (detail))]))
            central?.cancelPeripheralConnection(peripheral)
            finishConnectionState()
            setStatus(CWL("通知状态失败：{1}。已断开并复位；业务会话仍未接入。", [String(describing: (detail))]))
            return
        }
        notificationPhase = .error(detail)
        notifyCharacteristic = nil
        transmitCharacteristic = nil
        roleResolution = .notChecked
        updateNIUSummary()
        updateNotificationUI()
        updateWheelCaptureLiveStatus()
        setStatus(CWL("通知状态失败：{1}。已复位；业务会话仍未接入。", [String(describing: (detail))]))
    }

    private func refreshCharacteristicRoles(for service: CBService, peripheral: CBPeripheral) {
        guard let match = niuMatch,
              service.uuid.uuidString.lowercased() == match.serviceUUID.lowercased() else { return }
        invalidateNavigationTransport()
        let exactServiceCount = peripheral.services?.filter {
            $0.uuid.uuidString.lowercased() == match.serviceUUID.lowercased()
        }.count ?? 0
        let serviceCharacteristics = service.characteristics ?? []
        let descriptors = serviceCharacteristics.map {
            NiuBLECharacteristicDescriptor(uuid: $0.uuid.uuidString,
                                           properties: pureProperties($0.properties))
        }
        let resolution = NiuBLECharacteristicRoleResolver.resolve(
            match: match,
            exactServiceCount: exactServiceCount,
            characteristics: descriptors
        )
        if resolution.roles == nil {
            notifyCharacteristic = nil
            transmitCharacteristic = nil
            if notificationPhase != .off {
                resetNotificationState(disable: true)
            }
        }
        roleResolution = resolution
        if let roles = resolution.roles {
            notifyCharacteristic = serviceCharacteristics.first {
                $0.uuid.uuidString.lowercased() == roles.notifyUUID.lowercased()
            }
            transmitCharacteristic = serviceCharacteristics.first {
                $0.uuid.uuidString.lowercased() == roles.transmitUUID.lowercased()
            }
        }
        updateNIUSummary()
        updateNotificationUI()
        updateRadioDetails(for: peripheral)
        appendDiagnosticLog(.serviceMatched(protocolVersion: match.protocolVersion,
                                            notifyRole: resolution.roles != nil,
                                            transmitRole: resolution.roles != nil,
                                            acknowledgedWrite: resolution.roles?.isAcknowledgedWriteAvailable == true))
    }

    private func pureProperties(_ properties: CBCharacteristicProperties) -> NiuBLECharacteristicProperties {
        var result = NiuBLECharacteristicProperties(rawValue: 0)
        if properties.contains(.read) { result.insert(.read) }
        if properties.contains(.write) { result.insert(.write) }
        if properties.contains(.writeWithoutResponse) { result.insert(.writeWithoutResponse) }
        if properties.contains(.notify) { result.insert(.notify) }
        if properties.contains(.indicate) { result.insert(.indicate) }
        return result
    }

    // MARK: - Dashboard diagnostic tests (real GATT, gated writes)

    private func startNotificationConfigurationTest() {
        guard notificationTestPhase == .idle else { return }
        guard !isDisposed, let peripheral = connectedPeripheral, peripheral.state == .connected else {
            setNotificationTestResult(.unavailable, detail: CWL("未连接仪表。请先连接并完成服务发现。"))
            return
        }
        switch notificationPhase {
        case .listening:
            setNotificationTestResult(.unavailable, detail: CWL("通知已处于开启状态。本测试要求从“未订阅”开始；请先手动停止通知再重试，测试不会干扰现有订阅。"))
            return
        case .subscribing, .stopping:
            setNotificationTestResult(.unavailable, detail: CWL("通知正在切换，请等待完成后再测试。"))
            return
        case .off, .stopped, .timedOut, .error:
            break
        }
        guard roleResolution.roles != nil,
              let notify = notifyCharacteristic,
              notify.properties.contains(.notify) else {
            setNotificationTestResult(.unavailable, detail: CWL("未找到精确匹配的小牛通知特征，无法测试通知配置。"))
            return
        }
        guard !notify.isNotifying else {
            setNotificationTestResult(.unavailable, detail: CWL("设备仍报告通知已开启。本测试要求从“未订阅”开始；请先停止通知，测试不会打断现有订阅。"))
            return
        }
        notificationTestPhase = .subscribing
        notificationTestObservedPackets = 0
        notificationTestObservedBytes = 0
        notificationTestStatusLabel.text = CWL("通知配置测试进行中：正在请求订阅真实 GATT 通知…（仅配置与计数，不解析、不写入）")
        appendDiagnosticLog(.test(kind: .notificationConfiguration,
                                  state: .started,
                                  packets: 0,
                                  bytes: 0))
        startNotifications()
        guard notificationPhase == .subscribing else {
            finishNotificationTest(.failed,
                                   packets: 0,
                                   bytes: 0,
                                   detail: CWL("订阅请求未发出：连接、角色或通知状态已变化。"))
            return
        }
    }

    private func scheduleNotificationTestObservation(epoch: Int) {
        notificationTestWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.isDisposed,
                  self.notificationTestPhase == .observing,
                  self.connectionEpoch == epoch,
                  self.notificationPhase == .listening else { return }
            self.notificationTestWorkItem = nil
            self.notificationTestObservedPackets = self.notificationPacketCount
            self.notificationTestObservedBytes = self.notificationByteCount
            self.notificationTestPhase = .stopping
            self.notificationTestStatusLabel.text = CWL("观察结束：收到 {1} 包 / {2} 字节，正在请求停止通知并等待设备确认…", [String(describing: (self.notificationTestObservedPackets)), String(describing: (self.notificationTestObservedBytes))])
            self.stopNotifications()
            if self.notificationPhase != .stopping {
                self.finishNotificationTest(.failed,
                                            packets: self.notificationTestObservedPackets,
                                            bytes: self.notificationTestObservedBytes,
                                            detail: CWL("停止请求未发出或连接已变化，无法确认取消订阅，测试未通过。"))
            }
        }
        notificationTestWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + NiuBluetoothViewController.notificationObservationSeconds,
                                      execute: work)
    }

    private func finishNotificationTest(_ outcome: NotificationTestOutcome,
                                        packets: Int,
                                        bytes: Int,
                                        detail: String?) {
        guard notificationTestPhase != .idle else { return }
        notificationTestWorkItem?.cancel()
        notificationTestWorkItem = nil
        notificationTestPhase = .idle
        setNotificationTestResult(outcome, detail: detail, packets: packets, bytes: bytes)
        updateNotificationUI()
    }

    private func setNotificationTestResult(_ outcome: NotificationTestOutcome,
                                           detail: String?,
                                           packets: Int = 0,
                                           bytes: Int = 0) {
        let title: String
        switch outcome {
        case .succeeded: title = CWL("通知配置测试成功")
        case .failed: title = CWL("通知配置测试失败")
        case .timedOut: title = CWL("通知配置测试超时")
        case .cancelled: title = CWL("通知配置测试已取消")
        case .unavailable: title = CWL("通知配置测试不可用")
        }
        var text = CWL("{1}：RX 通知 {2} 包 / {3} 字节；TX 写入 0 次；业务 ACK 0 组（未确认）。本测试只验证通知订阅与取消订阅，不解析、不写入、不发送任何车辆指令。", [String(describing: (title)), String(describing: (packets)), String(describing: (bytes))])
        if let detail {
            text += "\n" + detail
        }
        notificationTestStatusLabel.text = text
        appendDiagnosticLog(.test(kind: .notificationConfiguration,
                                  state: outcome.logState,
                                  packets: packets,
                                  bytes: bytes))
    }

    private func consumeNotificationRequestElapsed() -> Int {
        guard let start = notificationRequestedAt else { return 0 }
        notificationRequestedAt = nil
        return Int(max(0, Date().timeIntervalSince(start)) * 1000)
    }

    // MARK: - Authorized sample navigation write (single file, explicit confirm)

    private func sampleWriteTestTapped() {
        guard sampleWriteSender == nil else {
            sampleWriteStatusLabel.text = CWL("写入测试不可用：已有传输进行中，请等待完成或重置。")
            return
        }
        guard let provider = navigationProvider else {
            setSampleWriteUnavailable(CWL("未接入已授权导航适配器：本机没有任何已授权的 NIU 导航编码器，因此不会写入特征。接入适配器并确认其已就绪后可重试。"))
            return
        }
        guard provider is NiuBLEAuthorizedNavigationAckSource else {
            setSampleWriteUnavailable(CWL("已授权适配器未提供已验证业务 ACK 解析，无法确认仪表是否接收；为避免误报成功，不会写入。"))
            return
        }
        guard !isDisposed,
              let peripheral = connectedPeripheral,
              peripheral.state == .connected else {
            setSampleWriteUnavailable(CWL("请先连接仪表并完成服务发现。"))
            return
        }
        guard notificationPhase == .listening else {
            setSampleWriteUnavailable(CWL("请先在“实时通知”中开启通知并确认已激活；写入测试要求通知处于已确认状态。"))
            return
        }
        guard isNavigationProviderLive(provider) else {
            setSampleWriteUnavailable(CWL("已授权适配器未就绪、与当前连接不匹配，或 TX 特征不支持有响应写入；请重新连接或检查适配器。"))
            return
        }
        if navigationTransport == nil {
            rebuildNavigationTransport()
        }
        guard let transport = navigationTransport,
              transport.isConnected,
              transport.pendingWriteCount == 0,
              transport.state == .idle else {
            setSampleWriteUnavailable(CWL("已授权写入通道未就绪或仍有未完成写入；不会并发发送，请稍后重试。"))
            return
        }
        guard let sample = sampleNavigationJPEG() else {
            setSampleWriteUnavailable(CWL("无法生成本地 345×255 示例导航图，未发送。"))
            return
        }
        let data = sample.jpegData
        guard sample.inspection.isCompatible else {
            let retryNote = sample.retryNote.map { CWL("；{1}", [String(describing: ($0))]) } ?? ""
            setSampleWriteUnavailable(CWL("本地示例导航图格式不可用（文件格式问题）：{1}{2}。未写入。", [String(describing: (sample.inspection.reason ?? sample.inspection.detail)), String(describing: (retryNote))]))
            return
        }
        guard data.count <= NiuBluetoothViewController.sampleMaximumBytes else {
            setSampleWriteUnavailable(CWL("本地示例导航图 {1} 字节超过测试上限 {2} 字节，未发送。", [String(describing: (data.count)), String(describing: (NiuBluetoothViewController.sampleMaximumBytes))]))
            return
        }
        guard data.count >= settings.minimumImageLength else {
            setSampleWriteUnavailable(CWL("本地示例导航图 {1} 字节小于最小长度 {2} 字节，未发送。", [String(describing: (data.count)), String(describing: (settings.minimumImageLength))]))
            return
        }
        let peer = peripheral.identifier
        let epoch = connectionEpoch
        let alert = UIAlertController(
            title: CWL("确认安全停车"),
            message: CWL("将通过已授权适配器向当前仪表写入一张本地生成的 345×255 示例导航图（{1} 字节）。请确认车辆已安全停放；只会发送这一次，不会自动重复。", [String(describing: (data.count))]),
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
        alert.addAction(UIAlertAction(title: CWL("我已安全停车，发送一次"), style: .destructive) { [weak self] _ in
            self?.performSampleWriteTest(expectedPeer: peer,
                                         expectedEpoch: epoch,
                                         expectedProvider: provider,
                                         expectedTransport: transport)
        })
        present(alert, animated: true)
    }

    private func performSampleWriteTest(expectedPeer: UUID,
                                        expectedEpoch: Int,
                                        expectedProvider: NiuBLEAuthorizedNavigationProvider,
                                        expectedTransport: NiuBLEProjectionNavigationTransport) {
        guard sampleWriteSender == nil,
              !isDisposed,
              notificationPhase == .listening,
              connectionEpoch == expectedEpoch,
              let peripheral = connectedPeripheral,
              peripheral.identifier == expectedPeer,
              peripheral.state == .connected,
              let provider = navigationProvider,
              provider === expectedProvider,
              provider is NiuBLEAuthorizedNavigationAckSource,
              navigationTransport === expectedTransport,
              expectedTransport.isConnected,
              expectedTransport.pendingWriteCount == 0,
              expectedTransport.state == .idle,
              isNavigationProviderLive(provider) else {
            setSampleWriteUnavailable(CWL("确认后连接、适配器或写入通道已变化，已取消本次写入。"))
            return
        }
        guard let sample = sampleNavigationJPEG() else {
            setSampleWriteUnavailable(CWL("无法生成本地 345×255 示例导航图，未发送。"))
            return
        }
        let data = sample.jpegData
        guard sample.inspection.isCompatible else {
            let retryNote = sample.retryNote.map { CWL("；{1}", [String(describing: ($0))]) } ?? ""
            setSampleWriteUnavailable(CWL("确认后示例导航图格式不可用（文件格式问题）：{1}{2}。未写入。", [String(describing: (sample.inspection.reason ?? sample.inspection.detail)), String(describing: (retryNote))]))
            return
        }
        let current = settings
        guard data.count <= NiuBluetoothViewController.sampleMaximumBytes else {
            setSampleWriteUnavailable(CWL("本地示例导航图 {1} 字节超过测试上限 {2} 字节，未发送。", [String(describing: (data.count)), String(describing: (NiuBluetoothViewController.sampleMaximumBytes))]))
            return
        }
        guard data.count >= current.minimumImageLength else {
            setSampleWriteUnavailable(CWL("本地示例导航图 {1} 字节小于最小长度 {2} 字节，未发送。", [String(describing: (data.count)), String(describing: (current.minimumImageLength))]))
            return
        }
        let configuration = NiuBLEProjectionConfiguration(
            minimumFileBytes: current.minimumImageLength,
            maximumFileBytes: max(current.minimumImageLength, NiuBluetoothViewController.sampleMaximumBytes),
            chunkGroupSize: current.ackGroupSize,
            maxRetriesPerGroup: 3,
            acknowledgementTimeout: max(0.2, TimeInterval(current.busyTimeoutMilliseconds) / 1000),
            maxPayloadBudget: current.payloadLimit > 0 ? current.payloadLimit : nil
        )
        let sender: NiuBLEProjectionSender
        do {
            sender = try NiuBLEProjectionSender(transport: expectedTransport,
                                                configuration: configuration)
        } catch {
            setSampleWriteUnavailable(CWL("发送器配置无效，未写入。"))
            return
        }
        sampleWriteRequestGeneration += 1
        sampleWriteSender = sender
        sampleWriteStartedAt = Date()
        sampleWriteByteCount = data.count
        sampleWriteChunkCount = 0
        appendDiagnosticLog(.test(kind: .sampleWrite,
                                  state: .started,
                                  packets: 0,
                                  bytes: data.count))
        do {
            try sender.begin(fileData: data,
                             width: UInt16(NiuBluetoothViewController.sampleNavigationWidth),
                             height: UInt16(NiuBluetoothViewController.sampleNavigationHeight),
                             speedKmh: nil,
                             now: ProcessInfo.processInfo.systemUptime)
        } catch {
            finishSampleWriteTest(.failed,
                                  detail: CWL("发送未开始：{1}", [String(describing: (String(describing: error)))]))
            return
        }
        publishSampleWriteProgress(sender)
        scheduleSampleWriteTick(generation: sampleWriteRequestGeneration)
        updateDiagnosticToolControls()
    }

    private func scheduleSampleWriteTick(generation: Int) {
        sampleWriteTimer?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self,
                  self.sampleWriteSender != nil,
                  self.sampleWriteRequestGeneration == generation else { return }
            self.sampleWriteTick(generation: generation)
        }
        sampleWriteTimer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + NiuBluetoothViewController.sampleWriteTickSeconds, execute: work)
    }

    private func sampleWriteTick(generation: Int) {
        guard let sender = sampleWriteSender,
              sampleWriteRequestGeneration == generation else { return }
        guard sender.isActive else {
            publishSampleWriteOutcome(sender)
            return
        }
        _ = sender.tick(now: ProcessInfo.processInfo.systemUptime)
        if sender.isActive {
            publishSampleWriteProgress(sender)
            scheduleSampleWriteTick(generation: generation)
        } else {
            publishSampleWriteOutcome(sender)
        }
    }

    private func publishSampleWriteProgress(_ sender: NiuBLEProjectionSender) {
        sampleWriteChunkCount = Int(sender.lastTransferDescriptor?.chunkCount ?? 0)
        guard case .awaitingAcknowledgement(let expected, let attempt) = sender.state else { return }
        let confirmed = sender.confirmedThroughIndex.map { String($0) } ?? CWL("无")
        sampleWriteStatusLabel.text = CWL("写入中：等待仪表确认到分片 {1}（第 {2} 次）· 已确认 {3} · 共 {4} 分片 / {5} 字节。", [String(describing: (expected)), String(describing: (attempt + 1)), String(describing: (confirmed)), String(describing: (sampleWriteChunkCount)), String(describing: (sampleWriteByteCount))])
    }

    private func publishSampleWriteOutcome(_ sender: NiuBLEProjectionSender) {
        switch sender.state {
        case .completed:
            finishSampleWriteTest(.succeeded, detail: nil)
        case .failed(let error):
            finishSampleWriteTest(.failed, detail: CWL("发送器报告：{1}", [String(describing: (String(describing: error)))]))
        case .idle, .awaitingAcknowledgement:
            finishSampleWriteTest(.cancelled, detail: CWL("发送器未处于活动状态。"))
        }
    }

    private func cancelSampleWriteTest(detail: String) {
        guard sampleWriteSender != nil else { return }
        finishSampleWriteTest(.cancelled, detail: detail)
    }

    private func finishSampleWriteTest(_ outcome: NiuBLEDiagnosticLog.TestState, detail: String?) {
        sampleWriteTimer?.cancel()
        sampleWriteTimer = nil
        guard sampleWriteSender != nil else { return }
        sampleWriteSender = nil
        let elapsed = sampleWriteStartedAt.map { max(0, Date().timeIntervalSince($0)) } ?? 0
        sampleWriteStartedAt = nil
        invalidateNavigationTransport()
        appendDiagnosticLog(.test(kind: .sampleWrite,
                                  state: outcome,
                                  packets: sampleWriteChunkCount,
                                  bytes: sampleWriteByteCount))
        let seconds = String(format: "%.1f", elapsed)
        switch outcome {
        case .succeeded:
            sampleWriteStatusLabel.text = CWL("写入测试成功：仪表已确认全部 {1} 分片 / {2} 字节（耗时 {3} 秒）。仅发送了一张本地示例导航图（传输确认不代表仪表已显示）。", [String(describing: (sampleWriteChunkCount)), String(describing: (sampleWriteByteCount)), String(describing: (seconds))])
        case .failed:
            sampleWriteStatusLabel.text = CWL("写入测试失败：{1} · {2} 分片 / {3} 字节 · 耗时 {4} 秒。已停止后续写入，未发送任何其他数据。", [String(describing: (detail ?? CWL("未获得全部确认"))), String(describing: (sampleWriteChunkCount)), String(describing: (sampleWriteByteCount)), String(describing: (seconds))])
        case .cancelled:
            sampleWriteStatusLabel.text = CWL("写入测试已取消：{1} · 已停止后续写入。", [String(describing: (detail ?? CWL("状态已复位")))])
        case .started, .unavailable:
            sampleWriteStatusLabel.text = detail ?? CWL("写入测试状态已更新。")
        }
        updateDiagnosticToolControls()
    }

    private func setSampleWriteUnavailable(_ detail: String) {
        sampleWriteStatusLabel.text = CWL("写入测试不可用：") + detail
        appendDiagnosticLog(.test(kind: .sampleWrite, state: .unavailable, packets: 0, bytes: 0))
        updateDiagnosticToolControls()
    }

    private func sampleNavigationJPEG() -> NiuBLEPreparedNavigationImage? {
        guard let image = sampleNavigationImage(
            width: NiuBluetoothViewController.sampleNavigationWidth,
            height: NiuBluetoothViewController.sampleNavigationHeight
        ) else { return nil }
        let quality = Double(min(NiuBluetoothViewController.sampleJPEGMaximumQuality,
                                 max(1, settings.firstJPEGQuality))) / 100
        guard let data = image.jpegData(compressionQuality: CGFloat(quality)) else { return nil }
        let retry = NiuAdaptiveNavigationJPEG.adoptNon420Retry(
            initialData: data,
            initialQuality: quality,
            initialIterations: 1,
            expectedWidth: NiuBluetoothViewController.sampleNavigationWidth,
            expectedHeight: NiuBluetoothViewController.sampleNavigationHeight,
            maximumBytes: NiuBluetoothViewController.sampleMaximumBytes,
            encoder: { retryQuality in
                image.jpegData(compressionQuality: CGFloat(retryQuality))
            })
        return NiuBLEPreparedNavigationImage(jpegData: retry.jpegData,
                                             width: NiuBluetoothViewController.sampleNavigationWidth,
                                             height: NiuBluetoothViewController.sampleNavigationHeight,
                                             quality: retry.quality,
                                             searchIterations: retry.iterations,
                                             retryNote: retry.warning)
    }

    private func updateDiagnosticToolControls() {
        guard isViewLoaded else { return }
        let connected = connectedPeripheral != nil && !isDisposed
        sampleWriteButton.isEnabled = connected
            && notificationPhase == .listening
            && sampleWriteSender == nil
            && notificationTestPhase == .idle
    }

    // MARK: - Adaptive image transfer, magic wheel and navigation tests

    private func loadWheelSettings(output: Int) -> NiuWheelSettings {
        let video = NiuVideoSettings.load()
        let compatibilityDefault = output == NiuWheelSettings.niuOutputIdentifier &&
            NiuPreset.isNxtHyperScope(model: video.model, preset: video.preset)
        return NiuWheelSettings.load(output: output,
                                     nxtHyperCompatibilityDefault: compatibilityDefault)
    }

    private func reloadAuthorizedIntegrationSettings() {
        let wheel = loadWheelSettings(output: wheelOutputIdentifier)
        authorizedIntegration.wheelRouter.update(settings: wheel)
        refreshAuthorizedSessionBinding()
        updateImageTransferControls()
        updateWheelStatus()
    }

    /// Settings pages update the per-output magic wheel switches while a BLE
    /// projection controller may already be embedded on the home card.
    func reloadWheelSettings() {
        guard isViewLoaded else { return }
        reloadAuthorizedIntegrationSettings()
    }

    private var dashboardWheelSessionCurrent: Bool {
        guard let version = networkProvisioningProtocolVersion, version == 20 || version == 21 else { return false }
        return networkProvisioningSessionCurrent
    }

    fileprivate var checksWheelPairing: Bool {
        wheelPairingTarget?.requiresCheck(measuredVersion: niuMatch?.protocolVersion) == true
    }

    private func wheelPairingStillCurrent(_ revision: UInt64) -> Bool {
        guard checksWheelPairing, checkedWheelEpoch == connectionEpoch,
              let target = wheelPairingTarget, let peer = connectedPeripheral,
              NiuKqiCredentialVault.shared.validationRevision() == revision,
              NiuBLEPreset.selected?.digest == target.preset,
              NiuLocalDashboardProfile.hashIdentifier(peer.identifier.uuidString) == target.preset,
              canRetainWheelAuxiliary?() == true else { return false }
        return NiuKqiCredentialVault.shared.savedCloudSOCIdentity() == target.vehicle
    }

    private func clearWheelPairingAttempt() {
        pendingWheelConfirmationEpoch = nil
        checkedWheelEpoch = nil
        wheelPairingAlert?.dismiss(animated: false)
        wheelPairingAlert = nil
    }

    private func stopWheelPairing(_ reason: NiuWheelPairingEvent) {
        appendDiagnosticLog(.wheelPairing(reason))
        disconnectRequested()
        setStatus(reason.localizedText())
    }

    private func wheelPairingCheck(_ peripheral: CBPeripheral) -> NiuWheelPairingEvent {
        guard let target = wheelPairingTarget, canRetainWheelAuxiliary?() == true,
              let summary = NiuKqiCredentialVault.shared.projectionSummary(),
              summary.protocolVersion == 20 else { return .changed }
        return target.check(currentVehicle: summary.vehicleDigest, selected: NiuBLEPreset.selected?.digest,
                            connected: NiuLocalDashboardProfile.hashIdentifier(peripheral.identifier.uuidString),
                            bound: summary.boundPeerDigest, history: NiuBLEPreset.previousBindings)
    }

    /// Only the NXT Hyper v20 auxiliary route needs a first-use choice.
    /// CoreBluetooth does not expose a peripheral MAC. Names are display-only.
    private func prepareWheelNotifications(_ peripheral: CBPeripheral) {
        guard checksWheelPairing else {
            recordConnection("魔术轮辅助连接：正在订阅仪表通知")
            startNotifications()
            return
        }
        guard pendingWheelConfirmationEpoch == nil else { return }
        let check = wheelPairingCheck(peripheral)
        switch check {
        case .bound, .previousPair:
            appendDiagnosticLog(.wheelPairing(check))
            checkedWheelEpoch = connectionEpoch
            startNotifications()
        case .needsConfirmation:
            appendDiagnosticLog(.wheelPairing(check))
            pendingWheelConfirmationEpoch = connectionEpoch
            resumeWheelConfirmation()
        default:
            stopWheelPairing(check)
        }
    }

    func resumeWheelConfirmation() {
        guard let epoch = pendingWheelConfirmationEpoch, epoch == connectionEpoch,
              !isDisposed, wheelPairingAlert == nil, let peripheral = connectedPeripheral,
              UIApplication.shared.applicationState == .active,
              let presenter = wheelPairingPresenter?(), presenter.viewIfLoaded?.window != nil,
              presenter.presentedViewController == nil, !presenter.isBeingDismissed else { return }
        guard wheelPairingCheck(peripheral) == .needsConfirmation,
              let summary = NiuKqiCredentialVault.shared.projectionSummary(),
              let preset = NiuBLEPreset.selected else { stopWheelPairing(.changed); return }
        let alert = UIAlertController(title: CWL("确认魔术轮连接"),
            message: CWL("账号车辆「{1}」尚未绑定蓝牙预设「{2}」。确认是同一辆车后再尝试认证。跳过不影响 Wi-Fi 投屏。",
                         [summary.label, preset.name]), preferredStyle: .alert)
        let respond: (Bool) -> Void = { [weak self, weak peripheral] confirmed in
            guard let self, let peripheral, !self.isDisposed,
                  self.pendingWheelConfirmationEpoch == epoch, self.connectionEpoch == epoch,
                  self.connectedPeripheral === peripheral else { return }
            self.pendingWheelConfirmationEpoch = nil
            self.wheelPairingAlert = nil
            guard confirmed else { self.stopWheelPairing(.skipped); return }
            guard self.notificationPhase == .off, self.wheelPairingCheck(peripheral) == .needsConfirmation
            else { self.stopWheelPairing(.changed); return }
            self.appendDiagnosticLog(.wheelPairing(.confirmed))
            self.checkedWheelEpoch = epoch
            self.startNotifications()
        }
        alert.addAction(UIAlertAction(title: CWL("跳过本次连接"), style: .cancel) { _ in respond(false) })
        alert.addAction(UIAlertAction(title: CWL("尝试车辆认证"), style: .default) { _ in respond(true) })
        wheelPairingAlert = alert
        presenter.present(alert, animated: true)
    }

    /// Opt-in NXT Hyper compatibility recognition is limited to the listening,
    /// currently bound/authorized v20 Bluetooth auxiliary connection of NIU Wi-Fi.
    private var nxtHyperWheelCompatibilityEligible: Bool {
        guard presentationMode == .wheelAuxiliary,
              wheelOutputIdentifier == NiuWheelSettings.niuOutputIdentifier,
              notificationPhase == .listening,
              let match = niuMatch else { return false }
        let video = NiuVideoSettings.load()
        guard NiuPreset.isNxtHyperScope(model: video.model, preset: video.preset) else { return false }
        let wheel = loadWheelSettings(output: wheelOutputIdentifier)
        return NiuWheelCompatibilityGate.allows(
            output: wheelOutputIdentifier,
            protocolVersion: match.protocolVersion,
            isWheelAuxiliaryConnection: dashboardWheelSessionCurrent,
            settings: wheel)
    }

    private func refreshAuthorizedSessionBinding() {
        let registry = NiuAuthorizedVehicleAdapterRegistry.shared
        let registrySource = registry.projectionInfoSource
        let liveProjectionOwned = liveSessionController.isCurrent
            && liveOwnedProjectionSource != nil
            && registrySource === liveOwnedProjectionSource
        guard !isDisposed, notificationPhase == .listening,
              let provider = navigationProvider, isNavigationProviderLive(provider) else {
            authorizedIntegration.setBusinessSessionBound(dashboardWheelSessionCurrent)
            // A Wi-Fi-only live session owns its projection source; repeated
            // notification/refresh calls must not clear it.
            if liveProjectionOwned { return }
            clearPageProjectionSourceIfOwned()
            return
        }
        authorizedIntegration.setBusinessSessionBound(true)
        if liveProjectionOwned {
            // Keep the live session's own source instead of replacing it with a
            // navigation-provider cast.
            return
        }
        if let source = provider as? NiuWiFiProjectionInfoSource {
            // An installed production coordinator owns the projection source;
            // the debug page must not replace it while it is open or on close.
            guard registry.installedProjectionCoordinator == nil else {
                return
            }
            let current = registry.projectionInfoSource
            // Never replace a source owned by another integration.
            guard current == nil || current === source || current === pageProjectionSource else {
                return
            }
            pageProjectionSource = source
            registry.projectionInfoSource = source
        } else {
            clearPageProjectionSourceIfOwned()
        }
    }

    /// Never remove a coordinator installed by an independent integration.
    private func clearPageProjectionSourceIfOwned() {
        guard let pageProjectionSource else { return }
        if NiuAuthorizedVehicleAdapterRegistry.shared.projectionInfoSource === pageProjectionSource {
            NiuAuthorizedVehicleAdapterRegistry.shared.projectionInfoSource = nil
        }
        self.pageProjectionSource = nil
    }

    private func liveAuthorizedTransport() -> NiuBLEProjectionTransport? {
        guard !isDisposed, notificationPhase == .listening,
              let provider = navigationProvider, isNavigationProviderLive(provider) else {
            return nil
        }
        return navigationTransport
    }

    private func runLocalWheelTest(_ direction: NiuWheelDirection) {
        let handling = authorizedIntegration.handleLocalWheelTest(direction)
        updateWheelStatus(last: handling)
    }

    private func updateWheelStatus(last: NiuWheelHandling? = nil) {
        guard isViewLoaded else { return }
        let router = authorizedIntegration.wheelRouter
        let wheel = router.settings
        var text = wheel.enabled
            ? CWL("魔术轮：已开启（{1}）· 在「设置 → 车把按键」中修改", [wheel.invert ? CWL("方向反转") : CWL("方向正常")])
            : CWL("魔术轮：已关闭（在「设置 → 车把按键」中开启）")
        text += "\n" + CWL("业务会话：{1}", [router.isBusinessSessionBound ? CWL("已绑定（仅已授权适配器）") : CWL("未绑定：旋转会被忽略")])
        text += "\n" + CWL("计数：放大 {1} · 缩小 {2} · 忽略 {3} · 未绑定拒绝 {4} · 本地测试 {5}",
                           [String(router.counters.zoomInCommands), String(router.counters.zoomOutCommands),
                            String(router.counters.ignoredCommands), String(router.counters.rejectedWithoutSession),
                            String(router.counters.localTestDispatches)])
        if let last {
            switch last {
            case .rotated(let direction, let source):
                text += "\n" + CWL("最近：{1} · {2}", [direction.title,
                    source == .vehicle ? CWL("车辆旋转") : CWL("本机测试（未写入车辆）")])
            case .disabled:
                text += "\n" + CWL("最近：功能关闭，已忽略")
            case .noBusinessSession:
                text += "\n" + CWL("最近：未绑定业务会话，已忽略")
            case .ignoredNonRotation:
                text += "\n" + CWL("最近：按键/长按或未知值，已忽略")
            }
        }
        wheelStatusLabel.text = text
    }

    /// The dashboard provisioning session has no image navigation provider;
    /// the BLE image projection session reuses its own authorized live session
    /// for real dashboard-field notifications. Validate both without relaxing
    /// the separate provider gate.
    func deliverDecodedWheelCommand(_ command: NiuWheelDecodedCommand) {
        precondition(Thread.isMainThread)
        let imageSessionLive = windPhotoEnabled &&
            liveSessionController.state.isAuthorized &&
            liveSessionBindingMatches() &&
            (navigationProvider.map { isNavigationProviderLive($0) } ?? false)
        let navigationProviderLive = navigationProvider.map { isNavigationProviderLive($0) } ?? false
        let bound = NiuBLEWheelSessionPolicy.isNotificationBound(
            sourceIsDashboardField: command.source.usesDashboardSessionBinding,
            dashboardSessionCurrent: dashboardWheelSessionCurrent,
            navigationProviderLive: navigationProviderLive,
            bluetoothImageSessionLive: imageSessionLive)
        guard !isDisposed, notificationPhase == .listening, bound else {
            wheelStatusLabel.text = CWL("魔术轮：未绑定业务会话，已忽略本次旋转。")
            return
        }
        authorizedIntegration.wheelRouter.update(
            settings: loadWheelSettings(output: wheelOutputIdentifier))
        authorizedIntegration.setBusinessSessionBound(true)
        let handling = authorizedIntegration.handleDecodedWheelCommand(source: command.source,
                                                                        appCommand: command.appCommand)
        updateWheelStatus(last: handling)
    }

    // MARK: Image picker and transfer

    private func pickNavigationImage() {
        var configuration = PHPickerConfiguration()
        configuration.filter = .images
        configuration.selectionLimit = 1
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = self
        present(picker, animated: true)
    }

    /// Opens the bounded continuous local loopback page. It uses no BLE
    /// permission and never grants vehicle readiness.
    private func presentContinuousNavigationTest() {
        let controller = NiuContinuousNavigationTestViewController()
        controller.profile = imageProfile
        controller.mtuSize = settings.mtu
        controller.protocolVersion = previewProtocolResolution().version
        controller.expectedGeneration = connectionEpoch
        controller.localCapability = pendingLocalCapability
        controller.currentProjectionFrameProvider = currentProjectionFrameProvider
        controller.currentProjectionAvailabilityNote = currentProjectionAvailabilityNote
        controller.navigationCapabilityProvider = { [weak self] in
            self?.continuousNavigationCapabilitySnapshot()
        }
        controller.requestRateSync = { [weak self] attempt, generation in
            guard let self else { return }
            self.requestContinuousNavigationRateSync(attempt: attempt, generation: generation)
        }
        controller.onDiagnosticEvent = { [weak self] event in self?.appendDiagnosticLog(event) }
        continuousNavigationPage = controller
        if let navigation = navigationController {
            navigation.pushViewController(controller, animated: true)
        } else {
            present(UINavigationController(rootViewController: controller), animated: true)
        }
    }

    /// Fresh typed evidence from the optional live adapter. It returns nil when
    /// no adapter exists; a stale/non-live provider yields no evidence, never
    /// readiness.
    private func continuousNavigationCapabilitySnapshot() -> NiuNavigationCapabilitySnapshot? {
        guard let provider = navigationProvider,
              let adapter = provider as? NiuNavigationAuthorizedCapabilitySyncAdapter else {
            return nil
        }
        return NiuNavigationCapabilitySnapshot(
            evidence: isNavigationProviderLive(provider) ? adapter.navigationCapabilityEvidence : nil,
            expectedGeneration: connectionEpoch
        )
    }

    /// Forwards one semantic rate-sync request to the live adapter. There is no
    /// raw write and no fallback when validation fails.
    private func requestContinuousNavigationRateSync(attempt: Int, generation: Int) {
        let epoch = connectionEpoch
        guard let provider = navigationProvider,
              let adapter = provider as? NiuNavigationAuthorizedCapabilitySyncAdapter,
              let page = continuousNavigationPage,
              isNavigationProviderLive(provider),
              generation == epoch else { return }
        adapter.requestNavigationRateSync(attempt: attempt, generation: generation) {
            [weak self, weak page, weak provider] reply in
            DispatchQueue.main.async {
                guard let self,
                      let page,
                      let provider,
                      self.continuousNavigationPage === page,
                      self.navigationProvider === provider,
                      self.connectionEpoch == epoch,
                      self.isNavigationProviderLive(provider),
                      reply.attempt == attempt,
                      reply.generation == generation else { return }
                page.receiveRealRateSyncReply(reply)
            }
        }
    }

    private func preparePickedImage(_ data: Data) {
        imageStatusLabel.text = CWL("正在按当前图片预算自动压缩…")
        let selection = activeTransportSelection() ?? freshTransportSelection()
        let profile = effectiveImageProfile(imageProfile, selection: selection)
        let quality = preparedImageCount == 0 ? NiuPhotoField.first : .next
        let initialQuality = windPhotoEnabled ? Double(quality.read()) / 100
            : (preparedImageCount == 0 ? NiuAdaptiveNavigationImageProfile.firstImageQuality
                : NiuAdaptiveNavigationImageProfile.subsequentImageQuality)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result {
                try NiuAdaptiveNavigationImagePreparer.prepare(data: data,
                                                               profile: profile,
                                                               initialQuality: initialQuality)
            }
            DispatchQueue.main.async {
                guard let self else { return }
                switch result {
                case .success(let image):
                    self.preparedImage = image
                    self.preparedImageCount += 1
                    self.imagePreview = UIImage(data: image.jpegData)
                    self.imagePreviewView.image = self.imagePreview
                    self.imagePreviewView.isHidden = false
                    self.imageLoopbackButton.isEnabled = true
                    self.updateImageTransferControls()
                case .failure(let error):
                    self.preparedImage = nil
                    self.imagePreview = nil
                    self.imagePreviewView.isHidden = true
                    self.imageLoopbackButton.isEnabled = false
                    self.imageStatusLabel.text = CWL("图片准备失败：{1}", [String(describing: error)])
                    self.updateImageTransferControls(preserveStatus: true)
                }
            }
        }
    }

    private func imageSizeSummary(_ image: NiuBLEPreparedNavigationImage,
                                  readiness: NiuBLEIntegrationReadiness) -> String {
        let qualityText = image.quality > 0
            ? CWL("质量 {1}%（{2} 次）", [String(describing: (Int((image.quality * 100).rounded()))), String(describing: (image.searchIterations))])
            : CWL("质量由调用方提供")
        let inspection = image.inspection
        var parts: [String] = []
        parts.append(CWL("格式预检：{1}", [String(describing: (inspection.verdict))]))
        parts.append(CWL("JPEG 头：{1}", [String(describing: (inspection.detail))]))
        let sums = NiuBLEFileChecksumPolicy.diagnostics(image.jpegData)
        parts.append(String(format: "JPEG · SUM16 %04X · CRC16 %04X · CRC32 %08X",
                            sums.sum16, sums.crc16Modbus, sums.reflectedCRC32))
        if inspection.isHeaderValid, let reason = inspection.reason {
            parts.append(CWL("原因：{1}", [String(describing: (reason))]))
        }
        if let warning = inspection.warning {
            parts.append(CWL("提示：{1}", [String(describing: (warning))]))
        }
        if let retryNote = image.retryNote {
            parts.append(CWL("重试：{1}", [String(describing: (retryNote))]))
        }
        parts.append(CWL("文件：JPEG {1} 字节 / 上限 {2} 字节 · {3} · 每 {4} 片一组", [String(describing: (image.byteCount)), String(describing: (imageProfile.maximumFileBytes)), String(describing: (qualityText)), String(describing: (imageProfile.chunkGroupSize))]))
        parts.append(CWL("元数据：图片序号 1 · 手机类型 0（沿用现有值）"))
        for version in NiuAdaptiveNavigationImageProfile.supportedProtocolVersions {
            guard let usable = imageProfile.usableBytes(mtuSize: settings.mtu,
                                                        protocolVersion: version) else {
                parts.append(CWL("v{1}：无有效载荷", [String(describing: (version))]))
                continue
            }
            let chunks = NiuBLEProjectionFraming.chunkCount(byteLength: image.byteCount,
                                                            payloadBudget: usable)
            let groups = imageProfile.acknowledgementGroupCount(chunkCount: chunks)
            parts.append(CWL("v{1}：载荷 {2} · 分片 {3} · 确认 {4} 组", [String(describing: (version)), String(describing: (usable)), String(describing: (chunks)), String(describing: (groups))]))
        }
        if let usable = readiness.usableBytes {
            parts.append(CWL("发送通道：可用（实际每片载荷 {1} 字节，来自已授权会话）", [String(describing: (usable))]))
        } else {
            parts.append(CWL("发送通道：不可用（通道问题，非文件格式）· {1}", [String(describing: (readiness.detail))]))
        }
        return parts.joined(separator: "\n")
    }

    private var singleTestConnectionValid: Bool {
        guard presentationMode == .singleImageTest else { return true }
        guard let peer = connectedPeripheral?.identifier, notificationPhase == .listening,
              liveSessionController.state.isAuthorized, liveSessionBindingMatches(),
              NiuBLEPreset.selected?.digest == NiuLocalDashboardProfile.hashIdentifier(peer.uuidString) else { return false }
        return NiuKqiCredentialVault.shared.current(for: peer) != nil
    }

    private func updateImageTransferControls(preserveStatus: Bool = false) {
        guard isViewLoaded else { return }
        let selection = activeTransportSelection() ?? freshTransportSelection()
        let effectiveProfile = effectiveImageProfile(imageProfile, selection: selection)
        let readiness = authorizedIntegration.imageReadiness(
            effectiveProfile,
            fileChecksumPolicy: authorizedFileChecksumPolicy)
        let hasImage = preparedImage != nil
        let formatCompatible = preparedImage?.inspection.isCompatible ?? false
        let idle = !authorizedIntegration.isTransferActive && livePhotoID == nil
            && imagePreparationID == nil && !v21SlowFirstPhotoPending
        livePhotoButton.setTitle(usesIndependentProjectionSource ? CWL("连续发送独立来源画面") : CWL("连续发送 CarPlay 画面"), for: .normal)
        if presentationMode == .singleImageTest {
            testCardPicker.isEnabled = idle && !photoSenderBusy
        }
        livePhotoButton.isEnabled = idle && readiness.usableBytes != nil && !isLocalLoopbackRunning
            && currentProjectionFrameProvider != nil
        imageContinuousButton.isEnabled = idle
        imagePickerButton.isEnabled = idle
        imageSendButton.isEnabled = idle && hasImage && formatCompatible && readiness.usableBytes != nil
            && !authorizedIntegration.isTransferActive && !isLocalLoopbackRunning && singleTestConnectionValid
        imageLoopbackButton.isEnabled = idle && hasImage && !isLocalLoopbackRunning
        imageStopButton.isEnabled = !idle || photoAutoStart.pendingEpoch != nil
        onProjectionChange?()
        guard !preserveStatus else { return }
        var text: String
        if presentationMode == .singleImageTest, let image = preparedImage {
            text = CWL("JPEG {1}×{2} · {3} / {4} 字节", [String(describing: (image.width)), String(describing: (image.height)), String(describing: (image.byteCount)), String(describing: (imageProfile.maximumFileBytes))])
            if let testImageNote { text += "\n" + testImageNote }
            if !image.inspection.isCompatible {
                text += "\n" + (image.inspection.reason ?? image.inspection.detail)
            } else if liveSessionController.state.isAuthorized && readiness.usableBytes == nil {
                text += "\n" + readiness.detail
            }
        } else if let image = preparedImage {
            text = CWL("已准备图片（单张预检，尚未发送）：") + "\n" + imageSizeSummary(image, readiness: readiness)
        } else {
            text = (presentationMode == .singleImageTest ? (testImageNote ?? CWL("正在准备测试图…")) : CWL("尚未选择图片。")) + "\n" + CWL("发送通道：{1}", [readiness.detail])
        }
        if authorizedIntegration.isTransferActive {
            text += "\n" + CWL("图片传输进行中…")
        }
        if let selection {
            text += "\n" + CWL("当前投屏策略：{1}（{2}）", [selection.effective.title,
                                                          selection.resolution.reason])
        }
        if previewProtocolResolution().version == 21 {
            let entryNote = selection?.profile.v21AutoNavigationLifecycle == true
                ? CWL("v2.1 图片导航：已开启自动进出图片导航（试验）；首次传图前按车辆总线请求进入，未知总线或写入成功 1500ms 未确认时回退手动，手动停止时仅在本次确认进入后退出一次。")
                : CWL("v2.1 图片导航：请先在仪表进入图片导航；手机不发送旧版 v20 模式切换指令，仍按开始与图片信息两次确认。")
            text += "\n" + entryNote
        }
        imageStatusLabel.text = text
    }

    private func runImageLoopback() {
        guard !isLocalLoopbackRunning, let image = preparedImage else { return }
        let profile = imageProfile
        let mtuSize = settings.mtu
        let version = previewProtocolResolution().version
        isLocalLoopbackRunning = true
        imageStatusLabel.text = CWL("本地回环：正在按 v{1}/MTU {2} 传输 {3} 字节…（模拟 1 片丢失，不发送）", [String(describing: (version)), String(describing: (mtuSize)), String(describing: (image.byteCount))])
        updateImageTransferControls(preserveStatus: true)
        appendDiagnosticLog(.test(kind: .navigationImage, state: .started, packets: 0,
                                  bytes: image.byteCount))
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = NiuBLEProjectionLoopback.run(profile: profile,
                                                      image: image,
                                                      mtuSize: mtuSize,
                                                      protocolVersion: version,
                                                      simulateDropAt: 0)
            DispatchQueue.main.async {
                guard let self else { return }
                self.isLocalLoopbackRunning = false
                let drop = result.simulatedDropIndex.map { CWL(" · 模拟丢失 #{1} 已重传", [String(describing: ($0))]) } ?? ""
                if result.completed, result.integrityVerified {
                    self.imageStatusLabel.text = CWL("本地回环成功（未发送）：{1} 字节 · 载荷 {2} · 分片 {3} · ACK {4} 组 · 重传 {5} 次 · 完整性一致{6}", [String(describing: (result.byteCount)), String(describing: (result.payloadBudget)), String(describing: (result.chunkCount)), String(describing: (result.ackGroupCount)), String(describing: (result.retransmissionCount)), String(describing: (drop))])
                } else {
                    let reason = result.error.map { String(describing: $0) } ?? CWL("未完成或完整性不一致")
                    self.imageStatusLabel.text = CWL("本地回环失败（未发送）：{1} 字节 · 分片 {2} · {3}{4}", [String(describing: (result.byteCount)), String(describing: (result.chunkCount)), String(describing: (reason)), String(describing: (drop))])
                }
                self.appendDiagnosticLog(.test(kind: .navigationImage,
                                               state: result.completed && result.integrityVerified ? .succeeded : .failed,
                                               packets: result.chunkCount,
                                               bytes: result.byteCount))
                self.updateImageTransferControls(preserveStatus: true)
            }
        }
    }

    @objc private func swipeTestCard(_ gesture: UISwipeGestureRecognizer) {
        guard gesture.state == .ended, testCardPicker.isEnabled, !photoSenderBusy else { return }
        let count = TestCard.allCases.count
        let delta = gesture.direction == .left ? 1 : -1
        testCardPicker.selectedSegmentIndex = (testCardPicker.selectedSegmentIndex + delta + count) % count
        prepareTestCard()
    }

    private func prepareTestCard() {
        let index = testCardPicker.selectedSegmentIndex
        guard TestCard.allCases.indices.contains(index) else { return }
        let card = TestCard.allCases[index]
        let selection = activeTransportSelection() ?? freshTransportSelection()
        let profile = effectiveImageProfile(imageProfile, selection: selection)
        let quality = Double(NiuPhotoField.first.read()) / 100
        preparedImage = nil
        testImageNote = nil
        imagePreviewView.image = nil
        imagePreviewView.isHidden = false
        imagePreviewView.accessibilityLabel = card.title
        defer { updateImageTransferControls() }
        guard let source = UIImage(named: card.rawValue) else {
            testImageNote = CWL("无法读取测试图。")
            return
        }
        // Use the complete test pattern, including all four crop marks.
        let size = CGSize(width: profile.width, height: profile.height)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let rendered = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            source.draw(in: CGRect(origin: .zero, size: size))
        }
        do {
            let photo = try NiuAdaptiveNavigationImagePreparer.prepare(
                image: rendered, profile: profile, initialQuality: quality)
            guard let preview = UIImage(data: photo.jpegData) else { throw NiuBLEImagePreparationError.decodeFailed }
            preparedImage = photo
            imagePreviewView.image = preview
            appendDiagnosticLog(.photoStage("测试图已准备 · \(photo.width)×\(photo.height) · \(photo.byteCount)/\(profile.maximumFileBytes) 字节 · 尚未发送"))
        } catch {
            let reason: String
            if case NiuBLEImagePreparationError.tooLarge(let bytes) = error {
                reason = bytes > 0 ? CWL("JPEG {1} 字节超出上限", [String(describing: (bytes))]) : CWL("JPEG 编码失败")
            } else {
                reason = (error as? NiuBLEImagePreparationError)?.description ?? CWL("图片处理失败")
            }
            let detail = CWL("测试图准备失败 · {1} · {2}×{3} · 上限 {4} 字节", [String(describing: (reason)), String(describing: (profile.width)), String(describing: (profile.height)), String(describing: (profile.maximumFileBytes))])
            testImageNote = detail
            imageStatusLabel.text = detail
            appendDiagnosticLog(.photoStage(detail))
        }
    }

    private func confirmImageSend() {
        guard let image = preparedImage else { return }
        allowVersionMismatchPromptOnExplicitRetry()
        if guardVersionMismatchAllowsSending({ [weak self] in self?.confirmImageSend() }) { return }
        let selection = activeTransportSelection()
        let effectiveProfile = effectiveImageProfile(imageProfile, selection: selection)
        let readiness = authorizedIntegration.imageReadiness(
            effectiveProfile,
            fileChecksumPolicy: authorizedFileChecksumPolicy)
        guard image.inspection.isCompatible else {
            let channelNote = readiness.usableBytes == nil
                ? CWL("；发送通道也不可用：{1}", [String(describing: (readiness.detail))])
                : ""
            let reason = image.inspection.reason ?? image.inspection.detail
            imageStatusLabel.text = CWL("图片发送已阻止（文件格式问题）：{1}{2}。未发送。", [String(describing: (reason)), String(describing: (channelNote))])
            return
        }
        guard readiness.usableBytes != nil else {
            imageStatusLabel.text = CWL("图片发送不可用（发送通道问题，非文件格式）：{1} 未发送。", [String(describing: (readiness.detail))])
            return
        }
        let alert = UIAlertController(
            title: CWL("确认安全停车"),
            message: CWL("将通过已授权通道向当前仪表发送一次本地图片（{1} 字节，{2}×{3}，格式兼容）。仅发送这一次，不会自动重复；传输确认不代表仪表已显示。", [String(describing: (image.byteCount)), String(describing: (image.inspection.width ?? image.width)), String(describing: (image.inspection.height ?? image.height))]) +
                (selection.map { CWL("\n当前投屏方式：{1}。", [String(describing: ($0.effective.title + " · " + $0.resolution.reason))]) } ?? "") +
                ((navigationProvider?.protocolVersion == 21)
                    ? "\n" + CWL("v2.1 图片导航：首次传图前按车辆总线请求进入图片导航（未知总线需手动进入），并按开始与图片信息两次确认。")
                    : ""),
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
        let epoch = connectionEpoch
        let confirmed = navigationProvider
        alert.addAction(UIAlertAction(title: CWL("我已安全停车，发送一次"), style: .destructive) { [weak self] _ in
            guard let self, let confirmed, self.connectionEpoch == epoch,
                  self.singleTestConnectionValid, self.preparedImage == image,
                  self.navigationProvider === confirmed, self.isNavigationProviderLive(confirmed) else { return }
            self.armV21SlowPhotoSessionIfNeeded()
            self.sendPreparedImageOnce()
        })
        present(alert, animated: true)
    }

    private var photoSenderBusy: Bool {
        liveReconnectActive || livePhotoID != nil || imagePreparationID != nil ||
            v21SlowFirstPhotoPending || authorizedIntegration.isTransferActive || isLocalLoopbackRunning
    }

    /// Called at grant and on the existing live-session tick. Authorization and
    /// the first rendered frame can arrive in either order.
    private func startAuthorizedPhotosIfReady() {
        guard photoAutoStart.pendingEpoch != nil else { return }
        let valid = !isDisposed && presentationMode == .projectionExperiment && windPhotoEnabled &&
            liveSessionController.state.isAuthorized && liveSessionBindingMatches()
        let busy = photoSenderBusy
        let provider = navigationProvider
        let frame: CVPixelBuffer? = {
            guard valid, !busy, viewIfLoaded?.window != nil, let peer = connectedPeripheral?.identifier,
                  NiuKqiCredentialVault.shared.current(for: peer) != nil,
                  let provider, (provider as AnyObject) === liveAttachedNavigationSource,
                  isNavigationProviderLive(provider),
                  authorizedIntegration.imageReadiness(
                      effectiveImageProfile(imageProfile, selection: freshTransportSelection()),
                      fileChecksumPolicy: authorizedFileChecksumPolicy).usableBytes != nil
            else { return nil }
            return currentProjectionFrameProvider?()
        }()
        guard photoAutoStart.claim(epoch: connectionEpoch, authorized: valid, busy: busy, ready: frame != nil),
              let provider, let frame else {
            if photoAutoStart.pendingEpoch != nil { imageStopButton.isEnabled = true }
            return
        }
        recordConnection("蓝牙投屏：已授权且画面就绪，自动连续发送")
        beginLivePhotos(provider, firstFrame: frame)
    }

    private func beginLivePhotos(_ provider: NiuBLEAuthorizedNavigationProvider, firstFrame: CVPixelBuffer? = nil) {
        guard !photoSenderBusy, isNavigationProviderLive(provider) else { return }
        invalidatePhotoContinuity()
        photoAutoStart.cancel()
        let id = UUID()
        livePhotoID = id
        photoSource = provider
        lastPhoto = nil
        singleFrame = false
        forceNextFrame = false
        resetLiveTransportSession(clearAutoSwitch: true)
        prepareLiveAdaptiveForNewSession()
        armLiveTransportSession()
        armV21SlowPhotoSessionIfNeeded()
        armLiveReconnectForLivePhotos()
        updateImageTransferControls()
        startBLENavigationPromptTimer()
        capturePhoto(id, firstFrame: firstFrame)
    }

    private func confirmLivePhotos() {
        guard livePhotoID == nil, !authorizedIntegration.isTransferActive else { return }
        allowVersionMismatchPromptOnExplicitRetry()
        if guardVersionMismatchAllowsSending({ [weak self] in self?.confirmLivePhotos() }) { return }
        let sourceName = usesIndependentProjectionSource ? CWL("独立来源画面") : CWL("CarPlay 画面")
        let selection = freshTransportSelection()
        let message: String
        if let selection, selection.effective == .compatible {
            message = CWL("当前") + sourceName + CWL("将按兼容模式发往已授权仪表（") +
                selection.resolution.reason + CWL("）。按兼容时序写入，不等待完整业务回执；已发送未确认会如实显示，不代表仪表已显示。离开页面、来源停止或写入失败即停止。")
        } else {
            let reason = selection?.resolution.reason ?? CWL("沿用现有标准确认")
            message = CWL("当前") + sourceName + CWL("将按标准模式发往已授权仪表（") + reason +
                CWL("）。首图收到完整回执后才继续，离开页面、来源停止或传输失败即停止。")
        }
        let alert = UIAlertController(title: CWL("连续发送") + sourceName,
            message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
        let epoch = connectionEpoch
        alert.addAction(UIAlertAction(title: CWL("已停车，开始发送"), style: .destructive) { [weak self] _ in
            guard let self, self.connectionEpoch == epoch, !self.authorizedIntegration.isTransferActive,
                  self.currentProjectionFrameProvider != nil,
                  let provider = self.navigationProvider, self.isNavigationProviderLive(provider) else { return }
            self.beginLivePhotos(provider)
        })
        present(alert, animated: true)
    }

    private func endLivePhotos(_ message: String? = nil) {
        stopBLENavigationPromptTimer()
        invalidatePhotoContinuity()
        resetV21SlowPhotoSession()
        cancelLiveReconnect(cleanupConnection: true)
        imageTransferTimer?.cancel()
        imageTransferTimer = nil
        imageTransferGeneration += 1
        livePhotoID = nil
        singleFrame = false
        forceNextFrame = false
        photoSource = nil
        lastPhoto = nil
        liveTransferStartedAt = 0
        liveStats.reset()
        liveCompatibilityModel = nil
        resetLiveTransportSession(clearAutoSwitch: true)
        if let message { imageStatusLabel.text = message }
        authorizedIntegration.endCompatibilitySession(reason: CWL("连续投屏结束"))
        updateImageTransferControls(preserveStatus: true)
    }

    private func prepareLiveAdaptiveForNewSession() {
        liveAdaptive.reset(upperQuality: NiuPhotoField.next.read(),
                           upperBytes: NiuPhotoField.limit.read())
        liveTransferStartedAt = 0
    }

    private func armLiveReconnectForLivePhotos() {
        liveReconnectScheduledWork?.cancel(); liveReconnectScheduledWork = nil
        liveReconnectWatchWork?.cancel(); liveReconnectWatchWork = nil
        liveReconnectActive = false
        liveReconnectBoundPeer = nil
        liveReconnectBoundDigest = nil
        liveReconnectBoundModel = nil
        guard NiuPhotoField.autoReconnect, livePhotoID != nil, !singleFrame,
              let peripheral = connectedPeripheral,
              let preset = NiuBLEPreset.selected,
              preset.digest == NiuLocalDashboardProfile.hashIdentifier(peripheral.identifier.uuidString),
              NiuKqiCredentialVault.shared.current(for: peripheral.identifier) != nil else {
            liveAutoReconnect.cancel(reason: nil)
            return
        }
        let peer = peripheral.identifier
        liveReconnectBoundPeer = peer
        liveReconnectBoundDigest = preset.digest
        liveReconnectBoundModel = NiuPhotoModel.current
        if !liveAutoReconnect.arm(identity: peer.uuidString) {
            liveReconnectBoundPeer = nil
            liveReconnectBoundDigest = nil
            liveReconnectBoundModel = nil
        }
    }

    private func liveReconnectContextMatches() -> Bool {
        guard !isDisposed, NiuPhotoField.autoReconnect, livePhotoID != nil, !singleFrame,
              let boundPeer = liveReconnectBoundPeer,
              let boundDigest = liveReconnectBoundDigest,
              let boundModel = liveReconnectBoundModel,
              boundModel == NiuPhotoModel.current,
              NiuBLEPreset.selected?.digest == boundDigest,
              NiuLocalDashboardProfile.hashIdentifier(boundPeer.uuidString) == boundDigest,
              NiuKqiCredentialVault.shared.current(for: boundPeer) != nil else { return false }
        return true
    }

    private func pauseLivePhotosForReconnect() {
        // Rotate the continuous-session id so any old nextPhoto timer or in-flight
        // JPEG callback fails its id guard instead of touching the resumed session.
        // Keep it non-nil while waiting so the continuous-send intent stays armed.
        invalidatePhotoContinuity()
        resetV21SlowPhotoSession()
        if livePhotoID != nil { livePhotoID = UUID() }
        imageTransferTimer?.cancel()
        imageTransferTimer = nil
        imageTransferGeneration += 1
        if imagePreparationID != nil {
            (navigationProvider as? NiuBLEAuthorizedNavigationModuleProvider)?.cancelPhotoPreparation()
            imagePreparationID = nil
        }
        if authorizedIntegration.isTransferActive { authorizedIntegration.stop() }
        authorizedIntegration.endCompatibilitySession(reason: CWL("自动重连"))
        liveCompatibilityModel = nil
        resetLiveTransportSession(clearAutoSwitch: false)
        pendingOutputJPEG = nil
        photoSource = nil
        liveTransferStartedAt = 0
        liveStats.reset()
    }

    // MARK: - Same-device phone-hotspot polling recovery

    private func isPhoneHotspotRecoveryConnection(_ peripheral: CBPeripheral) -> Bool {
        phoneHotspotRecovery.isRecovering &&
            phoneHotspotRecoveryBinding?.peer == peripheral.identifier
    }

    private func phoneHotspotRecoveryBindingMatchesCurrent(
        _ binding: PhoneHotspotRecoveryBinding
    ) -> Bool {
        let settings = NiuVideoSettings.load()
        guard !isDisposed, presentationMode == .networkProvisioning,
              let gate = provisioningGate, gate.isActive, gate.id == binding.gateID,
              gate.mode == .phoneHotspot,
              gate.state == .connecting || gate.state == .enablingNotifications ||
                gate.state == .authorizing || gate.state == .waitingForNetwork,
              provisioningEnvironmentIsCurrent(),
              let summary = NiuKqiCredentialVault.shared.projectionSummary(),
              summary.label == binding.accountVehicle,
              NiuKqiCredentialVault.shared.selectedVehicle() == binding.accountVehicle,
              settings.model == binding.model,
              NiuModelStore.load() == binding.model,
              settings.preset == binding.preset,
              let credential = NiuKqiCredentialVault.shared.current(for: binding.peer),
              credential.normalizedMac == binding.credentialMAC,
              credential.protocolVersion == binding.credentialProtocolVersion,
              provisioningCredentialLabel(for: binding.peer) == binding.accountVehicle,
              NiuKqiCredentialVault.shared.boundPeerDigest() == binding.digest,
              (NiuBLEPreset.selected.map({ $0.digest == binding.digest }) ??
                (gate.targetIsAutomatic && NiuKqiCredentialVault.shared.boundPeerDigest() == binding.digest)),
              central?.state == .poweredOn,
              UIApplication.shared.applicationState == .active else { return false }
        return true
    }

    private func phoneHotspotRecoveryContextMatches() -> Bool {
        guard let binding = phoneHotspotRecoveryBinding,
              ProcessInfo.processInfo.systemUptime < binding.deadline else { return false }
        return phoneHotspotRecoveryBindingMatchesCurrent(binding)
    }

    func phoneHotspotPollingRecoveryIsActive(expectedPeerDigest: String,
                                             accountVehicle: String,
                                             mode: NiuWifiLinkMode,
                                             model: NiuModelIdentity?,
                                             preset: NiuPreset) -> Bool {
        guard mode == .phoneHotspot, phoneHotspotRecovery.isRecovering,
              NiuPhoneHotspotCompatibility.applies(model: model, mode: mode),
              let binding = phoneHotspotRecoveryBinding,
              ProcessInfo.processInfo.systemUptime < binding.deadline,
              binding.digest == expectedPeerDigest,
              binding.accountVehicle == accountVehicle,
              binding.model == model, binding.preset == preset,
              let gate = provisioningGate, gate.isActive, gate.mode == .phoneHotspot,
              gate.id == binding.gateID else { return false }
        return true
    }

    /// Snapshot the exact same-device identity while the authorized session is
    /// still connected, at the moment a successful phone-hotspot submission
    /// hands off to read-only polling. Disconnect callbacks then validate this
    /// snapshot instead of querying connected-only gate/session helpers.
    @discardableResult
    func capturePhoneHotspotPollingRecoveryBinding(matches setup: NiuAuthorizedNetworkSetup?,
                                                   extraWait: TimeInterval) -> Bool {
        let settings = NiuVideoSettings.load()
        guard !isDisposed, presentationMode == .networkProvisioning,
              !phoneHotspotRecovery.isRecovering,
              let gate = provisioningGate, gate.isActive, gate.mode == .phoneHotspot,
              gate.state == .waitingForNetwork, provisioningAuthorizedNotified,
              NiuPhoneHotspotCompatibility.applies(model: settings.model, mode: .phoneHotspot),
              liveSessionController.state.isAuthorized, liveSessionBindingMatches(),
              liveSessionGate() == .ready,
              notificationPhase == .listening, notificationEpoch == connectionEpoch,
              let connected = connectedPeripheral, connected.state == .connected,
              let adapter = liveHotspot, adapter.projectionSessionIsActive,
              adapter.isPhoneHotspotCompatibilityAttempt,
              setup as AnyObject === adapter,
              let coordinator = liveOwnedProjectionSource as? NiuProjectionSessionCoordinator,
              coordinator.networkSetup as AnyObject === (adapter as AnyObject),
              coordinator.projectionConnectionGeneration > 0,
              NiuAuthorizedVehicleAdapterRegistry.shared.projectionInfoSource === coordinator,
              let context = liveSessionController.context,
              context.peerIdentifier == connected.identifier,
              UInt64(coordinator.projectionConnectionGeneration) == context.connectionGeneration,
              let peer = connectedPeripheral?.identifier,
              let digest = networkProvisioningPeerDigest, digest == gate.presetDigest,
              let summary = NiuKqiCredentialVault.shared.projectionSummary(),
              summary.label == gate.accountVehicle,
              NiuKqiCredentialVault.shared.selectedVehicle() == gate.accountVehicle,
              provisioningCredentialLabel(for: peer) == gate.accountVehicle,
              let credential = NiuKqiCredentialVault.shared.current(for: peer),
              credential.projectionFeatures?["wifi_navigation"] != false,
              (NiuBLEPreset.selected.map({ $0.digest == digest }) ??
                (gate.targetIsAutomatic && NiuKqiCredentialVault.shared.boundPeerDigest() == digest)),
              settings.model == NiuModelStore.load(),
              let protocolVersion = niuMatch?.protocolVersion ?? inferredProtocolVersion,
              [20, 21].contains(protocolVersion),
              (credential.protocolVersion == protocolVersion ||
               fxProTicketVerifiedForCurrentSession(peer: peer, credentials: credential) ||
               phoneHotspotLegacyNoTicketAuthorized(peer: peer, credentials: credential)),
              provisioningEnvironmentIsCurrent() else { return false }
        if let pending = pendingNetwork, !pending.op.isQuery { return false }
        let now = ProcessInfo.processInfo.systemUptime
        phoneHotspotRecoveryScheduledWork?.cancel()
        phoneHotspotRecoveryScheduledWork = nil
        phoneHotspotRecoveryWatchWork?.cancel()
        phoneHotspotRecoveryWatchWork = nil
        phoneHotspotRecovery = NiuPhoneHotspotRecovery()
        phoneHotspotRecoveryBinding = PhoneHotspotRecoveryBinding(
            gateID: gate.id, peer: peer, digest: digest,
            accountVehicle: gate.accountVehicle, model: settings.model,
            preset: settings.preset, credentialMAC: credential.normalizedMac,
            credentialProtocolVersion: credential.protocolVersion,
            protocolVersion: protocolVersion,
            connectionEpoch: connectionEpoch, notificationEpoch: notificationEpoch,
            generation: coordinator.projectionConnectionGeneration,
            adapterIdentity: ObjectIdentifier(adapter as AnyObject),
            coordinatorIdentity: ObjectIdentifier(coordinator as AnyObject),
            deadline: now + NiuPhoneHotspotCompatibility.pollBudget + extraWait)
        phoneHotspotRecoveryNotificationRequested = false
        phoneHotspotRecoveryAuthRequested = false
        phoneHotspotRecoverySawConnecting = false
        phoneHotspotRecoveryAttemptStartedAt = 0
        return true
    }

    private func beginPhoneHotspotPollingRecoveryIfNeeded(peripheral: CBPeripheral,
                                                          error: Error?) -> Bool {
        let settings = NiuVideoSettings.load()
        guard !phoneHotspotRecovery.isRecovering,
              !phoneHotspotRecoveryCleanupInProgress,
              presentationMode == .networkProvisioning,
              let binding = phoneHotspotRecoveryBinding,
              let gate = provisioningGate, gate.isActive,
              gate.id == binding.gateID, gate.mode == .phoneHotspot,
              gate.state == .waitingForNetwork, provisioningAuthorizedNotified,
              let connected = connectedPeripheral, connected === peripheral,
              connected.identifier == binding.peer,
              connectionEpoch == binding.connectionEpoch,
              notificationEpoch == binding.notificationEpoch,
              notificationPhase == .listening,
              NiuPhoneHotspotCompatibility.applies(model: binding.model, mode: .phoneHotspot),
              settings.model == binding.model,
              NiuModelStore.load() == binding.model,
              settings.preset == binding.preset,
              let adapter = liveHotspot,
              ObjectIdentifier(adapter as AnyObject) == binding.adapterIdentity,
              adapter.projectionSessionGeneration == binding.generation,
              let coordinator = liveOwnedProjectionSource as? NiuProjectionSessionCoordinator,
              ObjectIdentifier(coordinator as AnyObject) == binding.coordinatorIdentity,
              NiuAuthorizedVehicleAdapterRegistry.shared.projectionInfoSource === coordinator,
              let context = liveSessionController.context,
              context.peerIdentifier == binding.peer,
              context.connectionGeneration == UInt64(binding.generation),
              liveSessionController.state.isAuthorized,
              let summary = NiuKqiCredentialVault.shared.projectionSummary(),
              summary.label == binding.accountVehicle,
              NiuKqiCredentialVault.shared.selectedVehicle() == binding.accountVehicle,
              let credential = NiuKqiCredentialVault.shared.current(for: binding.peer),
              credential.normalizedMac == binding.credentialMAC,
              credential.protocolVersion == binding.credentialProtocolVersion,
              provisioningCredentialLabel(for: binding.peer) == binding.accountVehicle,
              NiuKqiCredentialVault.shared.boundPeerDigest() == binding.digest,
              (NiuBLEPreset.selected.map({ $0.digest == binding.digest }) ??
                (gate.targetIsAutomatic && NiuKqiCredentialVault.shared.boundPeerDigest() == binding.digest)),
              let negotiated = niuMatch?.protocolVersion ?? inferredProtocolVersion,
              negotiated == binding.protocolVersion,
              provisioningEnvironmentIsCurrent() else { return false }
        let now = ProcessInfo.processInfo.systemUptime
        guard now < binding.deadline else { return false }
        let identity = "\(binding.peer.uuidString)|\(binding.digest)|\(binding.preset.rawValue)"
        let continuing = phoneHotspotRecovery.phase == .resumed &&
            phoneHotspotRecovery.boundIdentity == identity
        if continuing {
            guard phoneHotspotRecovery.beginAfterDisconnect(at: now, allowed: true) else { return false }
        } else {
            phoneHotspotRecovery = NiuPhoneHotspotRecovery()
            guard phoneHotspotRecovery.arm(identity: identity, deadline: binding.deadline),
                  phoneHotspotRecovery.beginAfterDisconnect(at: now, allowed: true) else {
                phoneHotspotRecovery.cancel(reason: CWL("同设备恢复前置条件不满足"))
                return false
            }
        }
        guard gate.beginSameDeviceRecovery() else {
            phoneHotspotRecovery.cancel(reason: CWL("同设备恢复未启动"))
            return false
        }
        phoneHotspotRecoveryNotificationRequested = false
        phoneHotspotRecoveryAuthRequested = false
        phoneHotspotRecoverySawConnecting = false
        phoneHotspotRecoveryAttemptStartedAt = 0
        appendDiagnosticLog(.photoStage(
            "手机热点轮询中蓝牙断开：开始有限同设备自动重连（800ms 间隔，最多 4 次，不重发密码）"))
        setStatus(CWL("手机热点轮询中蓝牙断开，正在有限自动重连同一已选仪表（最多 4 次）…"))
        finishConnectionState(reason: error == nil ? 0 : 2)
        schedulePhoneHotspotRecoveryAttempt(
            after: phoneHotspotRecovery.delayRemaining(at: now))
        return true
    }

    private func schedulePhoneHotspotRecoveryAttempt(after delay: TimeInterval) {
        phoneHotspotRecoveryScheduledWork?.cancel()
        let token = phoneHotspotRecovery.currentToken
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.phoneHotspotRecoveryScheduledWork = nil
            guard self.phoneHotspotRecovery.phase == .waiting,
                  self.phoneHotspotRecovery.isCurrent(token) else { return }
            self.startPhoneHotspotRecoveryAttempt()
        }
        phoneHotspotRecoveryScheduledWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, delay), execute: work)
    }

    private func startPhoneHotspotRecoveryAttempt() {
        guard let binding = phoneHotspotRecoveryBinding else {
            stopPhoneHotspotPollingRecovery(
                message: CWL("蓝牙重连期间车辆、车型、预设或会话已变化，已停止自动重连。"),
                reason: .sessionChanged)
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        guard now < binding.deadline else {
            stopPhoneHotspotPollingRecovery(
                message: CWL("手机热点配网等待预算已到，已停止同设备自动重连；不会重发密码。"),
                reason: .timedOut)
            return
        }
        guard phoneHotspotRecoveryContextMatches() else {
            stopPhoneHotspotPollingRecovery(
                message: CWL("蓝牙重连期间车辆、车型、预设或会话已变化，已停止自动重连。"),
                reason: .sessionChanged)
            return
        }
        guard let attempt = phoneHotspotRecovery.nextAttempt(at: now) else {
            if phoneHotspotRecovery.phase == .exhausted {
                let expired = now >= binding.deadline
                stopPhoneHotspotPollingRecovery(
                    message: expired
                        ? CWL("手机热点配网等待预算已到，已停止同设备自动重连；不会重发密码。")
                        : CWL("蓝牙同设备自动重连 4 次仍未成功，已停止等待；不会重发密码，请手动重试。"),
                    reason: expired ? .timedOut : .notConnected)
            } else if phoneHotspotRecovery.phase == .waiting {
                schedulePhoneHotspotRecoveryAttempt(
                    after: phoneHotspotRecovery.delayRemaining(at: now))
            }
            return
        }
        guard let peripheral = central?.retrievePeripherals(withIdentifiers: [binding.peer]).first
                ?? discoveredPeripherals[binding.peer] else {
            failPhoneHotspotRecoveryAttempt(reason: CWL("找不到原绑定仪表"))
            return
        }
        guard provisioningGate?.beginSameDeviceRecovery() == true else {
            stopPhoneHotspotPollingRecovery(
                message: CWL("配网会话已变化，已停止同设备自动重连。"),
                reason: .sessionChanged)
            return
        }
        phoneHotspotRecoveryNotificationRequested = false
        phoneHotspotRecoveryAuthRequested = false
        phoneHotspotRecoverySawConnecting = false
        phoneHotspotRecoveryAttemptStartedAt = now
        appendDiagnosticLog(.photoStage(
            "手机热点同设备自动重连尝试 \(attempt.attempt)/\(NiuPhoneHotspotRecovery.maxAttempts) · 原绑定仪表"))
        setStatus(CWL("正在重连原绑定仪表并重新授权（{1}/{2}）…", [String(describing: (attempt.attempt)), String(describing: (NiuPhoneHotspotRecovery.maxAttempts))]))
        connect(peripheral)
        guard connectingPeripheral === peripheral else {
            failPhoneHotspotRecoveryAttempt(reason: CWL("原绑定仪表连接未启动"))
            return
        }
        schedulePhoneHotspotRecoveryWatch(attempt.token)
    }

    private func schedulePhoneHotspotRecoveryWatch(_ token: UInt64) {
        phoneHotspotRecoveryWatchWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.phoneHotspotRecoveryWatchWork = nil
            self.pollPhoneHotspotRecovery(token: token)
        }
        phoneHotspotRecoveryWatchWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    private func pollPhoneHotspotRecovery(token: UInt64) {
        guard phoneHotspotRecovery.isCurrent(token) else { return }
        guard let binding = phoneHotspotRecoveryBinding else {
            stopPhoneHotspotPollingRecovery(
                message: CWL("蓝牙重连期间车辆、车型、预设或会话已变化，已停止自动重连。"),
                reason: .sessionChanged)
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        guard now < binding.deadline else {
            stopPhoneHotspotPollingRecovery(
                message: CWL("手机热点配网等待预算已到，已停止同设备自动重连；不会重发密码。"),
                reason: .timedOut)
            return
        }
        guard phoneHotspotRecoveryContextMatches() else {
            stopPhoneHotspotPollingRecovery(
                message: CWL("蓝牙重连期间车辆、车型、预设或会话已变化，已停止自动重连。"),
                reason: .sessionChanged)
            return
        }
        switch phoneHotspotRecovery.phase {
        case .connecting:
            if connectingPeripheral?.identifier == binding.peer {
                phoneHotspotRecoverySawConnecting = true
            }
            if let connected = connectedPeripheral, connected.identifier == binding.peer {
                if roleResolution.roles != nil, notifyCharacteristic != nil,
                   notificationPhase == .off, !phoneHotspotRecoveryNotificationRequested {
                    phoneHotspotRecoveryNotificationRequested = true
                    startNotifications()
                }
                switch notificationPhase {
                case .listening:
                    if phoneHotspotRecovery.connected(token: token) {
                        phoneHotspotRecoveryAuthRequested = true
                        setStatus(CWL("蓝牙已重连并开启通知，正在重新授权同一车辆…"))
                    }
                case .error, .timedOut, .stopped:
                    failPhoneHotspotRecoveryAttempt(reason: CWL("通知恢复失败"))
                    return
                default:
                    break
                }
            } else if connectedPeripheral == nil && connectingPeripheral == nil &&
                        (phoneHotspotRecoverySawConnecting ||
                         now - phoneHotspotRecoveryAttemptStartedAt > 0.3) {
                failPhoneHotspotRecoveryAttempt(reason: CWL("蓝牙连接失败"))
                return
            }
            if now - phoneHotspotRecoveryAttemptStartedAt > NiuPhoneHotspotRecovery.attemptTimeout {
                failPhoneHotspotRecoveryAttempt(reason: CWL("蓝牙重连超时"))
                return
            }
        case .waitingAuthorization:
            guard connectedPeripheral?.identifier == binding.peer,
                  notificationPhase == .listening else {
                failPhoneHotspotRecoveryAttempt(reason: CWL("重连后链路再次断开"))
                return
            }
            let state = liveSessionController.state
            if state.isAuthorized {
                _ = resumePhoneHotspotPollingAfterRecovery(token: token)
                return
            }
            switch state {
            case .denied, .exhausted, .expired, .unavailable, .sdkMissing, .notReady:
                stopPhoneHotspotPollingRecovery(
                    message: CWL("车辆重新授权未通过，已停止蓝牙自动重连；请手动重试。"),
                    reason: .notAuthorized)
                return
            case .cancelled:
                stopPhoneHotspotPollingRecovery(
                    message: CWL("车辆重新授权已取消，已停止蓝牙自动重连。"),
                    reason: .cancelled)
                return
            case .disconnected:
                failPhoneHotspotRecoveryAttempt(reason: CWL("车辆授权会话断开"))
                return
            default:
                break
            }
            if now - phoneHotspotRecoveryAttemptStartedAt > NiuPhoneHotspotRecovery.attemptTimeout {
                failPhoneHotspotRecoveryAttempt(reason: CWL("车辆重新授权超时"))
                return
            }
        default:
            if phoneHotspotRecovery.isRecovering {
                stopPhoneHotspotPollingRecovery(
                    message: CWL("蓝牙重连状态异常，已停止自动重连。"),
                    reason: .notConnected)
            }
            return
        }
        schedulePhoneHotspotRecoveryWatch(token)
    }

    private func resumePhoneHotspotPollingAfterRecovery(token: UInt64) -> Bool {
        guard phoneHotspotRecovery.phase == .waitingAuthorization,
              let binding = phoneHotspotRecoveryBinding,
              phoneHotspotRecoveryContextMatches(),
              liveSessionController.state.isAuthorized,
              liveSessionBindingMatches(),
              let peripheral = connectedPeripheral,
              peripheral.identifier == binding.peer,
              peripheral.state == .connected,
              notificationPhase == .listening,
              notificationEpoch == connectionEpoch,
              let context = liveSessionController.context,
              context.peerIdentifier == binding.peer,
              context.protocolVersion == binding.protocolVersion,
              let credential = NiuKqiCredentialVault.shared.current(for: binding.peer),
              credential.normalizedMac == binding.credentialMAC,
              credential.protocolVersion == binding.credentialProtocolVersion,
              let gate = provisioningGate, gate.isActive, gate.id == binding.gateID,
              gate.mode == .phoneHotspot,
              let adapter = liveHotspot, adapter.projectionSessionIsActive,
              let business = adapter.link as? NiuPhoneHotspot20,
              business.vehicleName == binding.accountVehicle,
              business.generation > 0,
              UInt64(business.generation) == context.connectionGeneration,
              let coordinator = liveOwnedProjectionSource as? NiuProjectionSessionCoordinator,
              coordinator.projectionConnectionGeneration == business.generation,
              let recoveredSetup = coordinator.networkSetup,
              (recoveredSetup as AnyObject) === (adapter as AnyObject),
              recoveredSetup.setupVehicleName == binding.accountVehicle,
              NiuAuthorizedVehicleAdapterRegistry.shared.projectionInfoSource === coordinator,
              let evidence = networkProvisioningEvidence(matches: recoveredSetup),
              evidence.peerDigest == binding.digest,
              evidence.protocolVersion > 0,
              let callback = onPhoneHotspotPollingRecovered,
              business.resumePhoneHotspotPollingAfterAuthorization(),
              adapter.resumeRecoveredPhoneHotspotPolling(
                generation: coordinator.projectionConnectionGeneration),
              callback(coordinator, adapter),
              gate.completeSameDeviceRecovery(),
              phoneHotspotRecovery.authorized(token: token) else {
            stopPhoneHotspotPollingRecovery(
                message: CWL("蓝牙重连后的身份、授权或只读轮询校验未通过，已停止自动重连。"),
                reason: .notAuthorized)
            return false
        }
        phoneHotspotRecoveryWatchWork?.cancel()
        phoneHotspotRecoveryWatchWork = nil
        phoneHotspotRecoveryScheduledWork?.cancel()
        phoneHotspotRecoveryScheduledWork = nil
        phoneHotspotRecoveryNotificationRequested = false
        phoneHotspotRecoveryAuthRequested = false
        phoneHotspotRecoverySawConnecting = false
        phoneHotspotRecoveryAttemptStartedAt = 0
        phoneHotspotRecoveryBinding = PhoneHotspotRecoveryBinding(
            gateID: binding.gateID, peer: binding.peer, digest: binding.digest,
            accountVehicle: binding.accountVehicle, model: binding.model,
            preset: binding.preset, credentialMAC: binding.credentialMAC,
            credentialProtocolVersion: binding.credentialProtocolVersion,
            protocolVersion: binding.protocolVersion,
            connectionEpoch: connectionEpoch, notificationEpoch: notificationEpoch,
            generation: coordinator.projectionConnectionGeneration,
            adapterIdentity: ObjectIdentifier(adapter as AnyObject),
            coordinatorIdentity: ObjectIdentifier(coordinator as AnyObject),
            deadline: binding.deadline)
        appendDiagnosticLog(.photoStage(
            "手机热点同设备重连并重新授权成功 · 代次 \(coordinator.projectionConnectionGeneration) · 仅恢复只读轮询，未重发密码"))
        setStatus(CWL("蓝牙已重连并重新授权，继续只读查询车辆状态（未重发密码）…"))
        return true
    }

    private func failPhoneHotspotRecoveryAttempt(reason: String) {
        let token = phoneHotspotRecovery.currentToken
        guard phoneHotspotRecovery.isCurrent(token),
              phoneHotspotRecovery.phase == .connecting ||
                phoneHotspotRecovery.phase == .waitingAuthorization else { return }
        phoneHotspotRecoveryWatchWork?.cancel()
        phoneHotspotRecoveryWatchWork = nil
        let now = ProcessInfo.processInfo.systemUptime
        let more = phoneHotspotRecovery.failAttempt(token: token, at: now, reason: reason)
        cleanupPhoneHotspotRecoveryConnection()
        if more {
            let remaining = phoneHotspotRecovery.delayRemaining(at: now)
            appendDiagnosticLog(.photoStage(
                "手机热点同设备重连第 \(phoneHotspotRecovery.attemptCount)/\(NiuPhoneHotspotRecovery.maxAttempts) 次未成功：\(reason) · 准备有限重试"))
            setStatus(CWL("蓝牙重连未成功，准备有限重试（{1}/{2}）…", [String(describing: (phoneHotspotRecovery.attemptCount)), String(describing: (NiuPhoneHotspotRecovery.maxAttempts))]))
            schedulePhoneHotspotRecoveryAttempt(after: remaining)
        } else {
            appendDiagnosticLog(.photoStage("手机热点同设备重连次数耗尽：\(reason)"))
            stopPhoneHotspotPollingRecovery(
                message: CWL("蓝牙同设备自动重连未成功，已停止等待；不会重发密码，请手动重试。"),
                reason: .notConnected)
        }
    }

    private func cleanupPhoneHotspotRecoveryConnection() {
        guard !phoneHotspotRecoveryCleanupInProgress else { return }
        phoneHotspotRecoveryCleanupInProgress = true
        defer { phoneHotspotRecoveryCleanupInProgress = false }
        let target = connectedPeripheral ?? connectingPeripheral
        if liveSessionController.state.isActive { stopLiveVehicleSession() }
        if connectedPeripheral != nil { resetNotificationState(disable: true) }
        finishConnectionState(reason: 5)
        if let target { central?.cancelPeripheralConnection(target) }
    }

    private func stopPhoneHotspotPollingRecovery(message: String, reason: NiuProvisioningBlockReason) {
        phoneHotspotRecoveryScheduledWork?.cancel()
        phoneHotspotRecoveryScheduledWork = nil
        phoneHotspotRecoveryWatchWork?.cancel()
        phoneHotspotRecoveryWatchWork = nil
        let wasRecovering = phoneHotspotRecovery.isRecovering
        phoneHotspotRecovery.cancel(reason: message)
        phoneHotspotRecoveryBinding = nil
        if wasRecovering { cleanupPhoneHotspotRecoveryConnection() }
        if let gate = provisioningGate, gate.isActive {
            gate.fail(message, reason: reason)
            reportProvisioningState(gate.state)
        }
        appendDiagnosticLog(.photoStage("手机热点同设备自动重连停止：\(message)"))
        setStatus(message)
    }

    func cancelPhoneHotspotPollingRecovery(_ reason: String? = nil) {
        phoneHotspotRecoveryScheduledWork?.cancel()
        phoneHotspotRecoveryScheduledWork = nil
        phoneHotspotRecoveryWatchWork?.cancel()
        phoneHotspotRecoveryWatchWork = nil
        let wasRecovering = phoneHotspotRecovery.isRecovering
        let hadBinding = phoneHotspotRecoveryBinding != nil
        guard wasRecovering || hadBinding else { return }
        phoneHotspotRecovery.cancel(reason: reason)
        phoneHotspotRecoveryBinding = nil
        phoneHotspotRecoveryNotificationRequested = false
        phoneHotspotRecoveryAuthRequested = false
        phoneHotspotRecoverySawConnecting = false
        phoneHotspotRecoveryAttemptStartedAt = 0
        if wasRecovering {
            cleanupPhoneHotspotRecoveryConnection()
            if let gate = provisioningGate, gate.isActive {
                gate.fail(reason ?? CWL("已取消蓝牙自动重连。"), reason: .cancelled)
                reportProvisioningState(gate.state)
            }
        }
    }

    private func scheduleLiveReconnectAttempt(afterMilliseconds delayMs: Int) {
        liveReconnectScheduledWork?.cancel()
        let token = liveAutoReconnect.currentToken
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.liveReconnectScheduledWork = nil
            guard self.liveReconnectActive,
                  self.liveAutoReconnect.phase == .waiting,
                  self.liveAutoReconnect.currentToken == token else { return }
            self.startLiveReconnectAttempt()
        }
        liveReconnectScheduledWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, Double(delayMs) / 1000), execute: work)
    }

    private func startLiveReconnectAttempt() {
        guard liveReconnectActive, liveReconnectContextMatches(), central?.state == .poweredOn else {
            if liveReconnectActive {
                abortLiveReconnect(CWL("预设、车型、权限或蓝牙状态已变化，已停止自动重连，请手动重试。"))
            }
            return
        }
        let nowMs = Int(ProcessInfo.processInfo.systemUptime * 1000)
        guard let attempt = liveAutoReconnect.nextAttempt(nowMilliseconds: nowMs) else {
            if liveReconnectActive {
                let remaining = liveAutoReconnect.waitingRemainingMilliseconds(nowMilliseconds: nowMs)
                if remaining > 0 {
                    scheduleLiveReconnectAttempt(afterMilliseconds: max(1, remaining + 1))
                } else {
                    abortLiveReconnect(CWL("自动重连未继续，请手动重试。"))
                }
            }
            return
        }
        guard let peer = liveReconnectBoundPeer,
              let peripheral = central?.retrievePeripherals(withIdentifiers: [peer]).first
                ?? discoveredPeripherals[peer] else {
            failLiveReconnectAttempt(attempt, reason: "找不到原绑定仪表")
            return
        }
        liveReconnectNotificationRequested = false
        liveReconnectAuthRequested = false
        liveReconnectSawConnecting = false
        liveReconnectAttemptStartedAt = ProcessInfo.processInfo.systemUptime
        let progress = CWL("自动重连尝试 {1}/{2} · 原绑定仪表…", [String(describing: (attempt.attempt)), String(describing: (liveAutoReconnect.maxAttempts))])
        imageStatusLabel.text = progress
        appendDiagnosticLog(.photoStage("自动重连尝试 \(attempt.attempt)/\(liveAutoReconnect.maxAttempts) · 原绑定仪表"))
        connect(peripheral)
        scheduleLiveReconnectWatch(attempt)
        updateImageTransferControls(preserveStatus: true)
    }

    private func scheduleLiveReconnectWatch(_ attempt: NiuBLEAutoReconnectAttempt) {
        liveReconnectWatchWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.liveReconnectWatchWork = nil
            self.pollLiveReconnect(attempt)
        }
        liveReconnectWatchWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    private func pollLiveReconnect(_ attempt: NiuBLEAutoReconnectAttempt) {
        guard liveReconnectActive, liveAutoReconnect.isCurrent(attempt.token) else { return }
        guard liveReconnectContextMatches() else {
            abortLiveReconnect(CWL("预设、车型或权限已变化，已停止自动重连，请手动重试。"))
            return
        }
        guard central?.state == .poweredOn else {
            abortLiveReconnect(CWL("蓝牙不可用，已停止自动重连，请手动重试。"))
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        switch liveAutoReconnect.phase {
        case .connecting:
            if connectingPeripheral?.identifier == liveReconnectBoundPeer {
                liveReconnectSawConnecting = true
            }
            if let connected = connectedPeripheral, connected.identifier == liveReconnectBoundPeer {
                if roleResolution.roles != nil, notifyCharacteristic != nil,
                   notificationPhase == .off, !liveReconnectNotificationRequested {
                    liveReconnectNotificationRequested = true
                    startNotifications()
                }
                switch notificationPhase {
                case .listening:
                    if liveAutoReconnect.onConnected(token: attempt.token) {
                        guard liveReconnectContextMatches() else {
                            abortLiveReconnect(CWL("预设、车型或权限已变化，已停止自动重连，请手动重试。"))
                            return
                        }
                        liveReconnectAuthRequested = true
                        imageStatusLabel.text = CWL("自动重连已恢复连接与通知，等待车辆重新授权…")
                        appendDiagnosticLog(.photoStage("自动重连已恢复连接与通知 · 等待重新授权"))
                        startLiveVehicleSession()
                        if !liveSessionController.state.isActive && !liveSessionController.state.isAuthorized {
                            abortLiveReconnect(CWL("车辆重新授权未启动，请手动重试。"))
                            return
                        }
                    }
                case .error, .timedOut, .stopped:
                    failLiveReconnectAttempt(attempt, reason: "通知恢复失败")
                    return
                default:
                    break
                }
            } else if connectedPeripheral == nil && connectingPeripheral == nil &&
                        (liveReconnectSawConnecting || now - liveReconnectAttemptStartedAt > 0.3) {
                failLiveReconnectAttempt(attempt, reason: "蓝牙连接失败")
                return
            }
            if now - liveReconnectAttemptStartedAt > 35 {
                failLiveReconnectAttempt(attempt, reason: "自动重连超时")
                return
            }
        case .waitingAuthorization:
            guard connectedPeripheral?.identifier == liveReconnectBoundPeer,
                  notificationPhase == .listening else {
                failLiveReconnectAttempt(attempt, reason: "重连后链路再次断开")
                return
            }
            let state = liveSessionController.state
            if state.isAuthorized {
                if let provider = navigationProvider, isNavigationProviderLive(provider),
                   authorizedIntegration.imageReadiness(
                       imageProfile,
                       fileChecksumPolicy: authorizedFileChecksumPolicy
                   ).usableBytes != nil {
                    if liveAutoReconnect.onAuthorizationAvailable(token: attempt.token) {
                        resumeLivePhotosAfterReconnect()
                        return
                    }
                }
            } else {
                switch state {
                case .denied, .exhausted, .expired, .unavailable, .sdkMissing, .notReady:
                    abortLiveReconnect(CWL("车辆重新授权未通过，已停止自动重连，请手动重试。"))
                    return
                case .disconnected:
                    failLiveReconnectAttempt(attempt, reason: "车辆授权会话断开")
                    return
                case .cancelled:
                    abortLiveReconnect(CWL("自动重连已取消，请手动重试。"))
                    return
                default:
                    break
                }
            }
            if now - liveReconnectAttemptStartedAt > 45 {
                failLiveReconnectAttempt(attempt, reason: "重新授权超时")
                return
            }
        default:
            if liveReconnectActive {
                abortLiveReconnect(CWL("自动重连状态异常，请手动重试。"))
            }
            return
        }
        scheduleLiveReconnectWatch(attempt)
    }

    private func resumeLivePhotosAfterReconnect() {
        guard let id = livePhotoID,
              let peer = liveReconnectBoundPeer,
              connectedPeripheral?.identifier == peer,
              let provider = navigationProvider,
              isNavigationProviderLive(provider) else {
            abortLiveReconnect(CWL("蓝牙重连后授权通道不可用，请手动重试。"))
            return
        }
        liveReconnectActive = false
        liveReconnectScheduledWork?.cancel(); liveReconnectScheduledWork = nil
        liveReconnectWatchWork?.cancel(); liveReconnectWatchWork = nil
        photoSource = provider
        prepareLiveAdaptiveForNewSession()
        lastPhoto = nil
        singleFrame = false
        forceNextFrame = false
        pendingOutputJPEG = nil
        resetLiveTransportSession(clearAutoSwitch: false)
        armLiveTransportSession()
        armV21SlowPhotoSessionIfNeeded()
        imageStatusLabel.text = CWL("蓝牙已恢复并重新授权，从首图继续连续投屏。")
        appendDiagnosticLog(.photoStage("自动重连恢复 · 已重新授权，从首图继续"))
        updateImageTransferControls(preserveStatus: true)
        onProjectionChange?()
        capturePhoto(id)
    }

    private func failLiveReconnectAttempt(_ attempt: NiuBLEAutoReconnectAttempt, reason: String) {
        guard liveReconnectActive, liveAutoReconnect.isCurrent(attempt.token) else { return }
        liveReconnectWatchWork?.cancel(); liveReconnectWatchWork = nil
        liveReconnectActive = false
        cleanupPartialLiveReconnectConnection()
        let nowMs = Int(ProcessInfo.processInfo.systemUptime * 1000)
        let more = liveAutoReconnect.onAttemptFailed(token: attempt.token,
                                                     nowMilliseconds: nowMs,
                                                     reason: reason)
        liveReconnectNotificationRequested = false
        liveReconnectAuthRequested = false
        liveReconnectSawConnecting = false
        if more {
            liveReconnectActive = true
            let remaining = liveAutoReconnect.waitingRemainingMilliseconds(nowMilliseconds: nowMs)
            imageStatusLabel.text = CWL("自动重连第 {1}/{2} 次未成功，准备有限重试…", [String(describing: (attempt.attempt)), String(describing: (liveAutoReconnect.maxAttempts))])
            appendDiagnosticLog(.photoStage("自动重连第 \(attempt.attempt)/\(liveAutoReconnect.maxAttempts) 次未成功 · 继续退避"))
            scheduleLiveReconnectAttempt(afterMilliseconds: remaining)
            updateImageTransferControls(preserveStatus: true)
        } else {
            appendDiagnosticLog(.photoStage("自动重连失败次数耗尽 · 需手动重试"))
            endLivePhotos(CWL("自动重连已用完，请检查蓝牙与授权后手动重试。"))
        }
    }

    private func cleanupPartialLiveReconnectConnection() {
        guard !liveReconnectCleanupInProgress else { return }
        liveReconnectCleanupInProgress = true
        defer { liveReconnectCleanupInProgress = false }
        if liveSessionController.state.isActive { stopLiveVehicleSession() }
        if connectedPeripheral != nil { resetNotificationState(disable: true) }
        if let peripheral = connectedPeripheral ?? connectingPeripheral {
            central?.cancelPeripheralConnection(peripheral)
        }
        finishConnectionState(reason: 5)
    }

    private func abortLiveReconnect(_ message: String) {
        liveReconnectScheduledWork?.cancel(); liveReconnectScheduledWork = nil
        liveReconnectWatchWork?.cancel(); liveReconnectWatchWork = nil
        let wasActive = liveReconnectActive || liveAutoReconnect.isRecovering
        liveReconnectActive = false
        liveAutoReconnect.cancel(reason: nil)
        if wasActive { cleanupPartialLiveReconnectConnection() }
        endLivePhotos(message)
    }

    private func cancelLiveReconnect(cleanupConnection: Bool) {
        liveReconnectScheduledWork?.cancel(); liveReconnectScheduledWork = nil
        liveReconnectWatchWork?.cancel(); liveReconnectWatchWork = nil
        let wasActive = liveReconnectActive || liveAutoReconnect.isRecovering
        liveReconnectActive = false
        liveAutoReconnect.cancel(reason: nil)
        liveReconnectBoundPeer = nil
        liveReconnectBoundDigest = nil
        liveReconnectBoundModel = nil
        liveReconnectNotificationRequested = false
        liveReconnectAuthRequested = false
        liveReconnectSawConnecting = false
        if cleanupConnection && wasActive {
            cleanupPartialLiveReconnectConnection()
        }
    }

    private func startLiveReconnectAfterUnexpectedLoss() -> Bool {
        guard UIApplication.shared.applicationState != .background,
              livePhotoID != nil, !singleFrame, NiuPhotoField.autoReconnect,
              !liveReconnectActive, liveReconnectContextMatches() else { return false }
        let nowMs = Int(ProcessInfo.processInfo.systemUptime * 1000)
        guard liveAutoReconnect.onUnexpectedDisconnect(enabled: true, nowMilliseconds: nowMs) else {
            return false
        }
        pauseLivePhotosForReconnect()
        liveReconnectActive = true
        liveReconnectNotificationRequested = false
        liveReconnectAuthRequested = false
        liveReconnectSawConnecting = false
        liveReconnectAttemptStartedAt = 0
        let remaining = liveAutoReconnect.waitingRemainingMilliseconds(nowMilliseconds: nowMs)
        cleanupPartialLiveReconnectConnection()
        let attemptNumber = max(1, liveAutoReconnect.attemptCount + 1)
        imageStatusLabel.text = CWL("蓝牙意外断开，正在自动重连原绑定仪表（{1}/{2}）…", [String(describing: (attemptNumber)), String(describing: (liveAutoReconnect.maxAttempts))])
        appendDiagnosticLog(.photoStage("连续投屏意外断连 · 有限自动重连"))
        scheduleLiveReconnectAttempt(afterMilliseconds: remaining)
        updateImageTransferControls(preserveStatus: true)
        return true
    }

    private func startBLENavigationPromptTimer() {
        bleNavigationPromptTimer?.invalidate()
        let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
            self?.pumpBLENavigationPrompt()
        }
        RunLoop.main.add(timer, forMode: .common)
        bleNavigationPromptTimer = timer
    }

    private func stopBLENavigationPromptTimer() {
        bleNavigationPromptTimer?.invalidate()
        bleNavigationPromptTimer = nil
        bleNavigationPromptPendingToken &+= 1
        bleNavigationPromptSending = false
        bleNavigationPromptPendingFrames = []
        bleNavigationPromptPendingIndex = 0
        bleNavigationPromptWasActive = false
    }

    private func localHourMinuteForPrompt() -> (Int, Int) {
        let components = Calendar.current.dateComponents([.hour, .minute], from: Date())
        return (max(0, min(23, components.hour ?? 0)), max(0, min(59, components.minute ?? 0)))
    }

    /// Standard (non-compatibility) path: sends real NIU navigation prompt fields
    /// between image transfers through the same serialized authorized transport.
    private func pumpBLENavigationPrompt() {
        guard livePhotoID != nil, !singleFrame, !bleNavigationPromptSending,
              !authorizedIntegration.isTransferActive,
              !authorizedIntegration.isCompatibilityTimelineActive,
              let transport = navigationTransport, transport.isConnected,
              transport.state == .idle,
              let provider = navigationProvider, isNavigationProviderLive(provider) else { return }
        let enabled = NiuMapInfoBoxSettings.useBLENiuNavigationPrompt()
        let prompt = enabled ? currentBLENavigationPromptProvider?() : nil
        let now = ProcessInfo.processInfo.systemUptime
        let wantPrompt = prompt != nil
        let wantClear = !wantPrompt && bleNavigationPromptWasActive
        guard wantPrompt || wantClear else { return }
        if wantPrompt, now - bleNavigationPromptLastSentAt < NiuBLENavigationPromptCodec.intervalSeconds {
            return
        }
        if wantClear, now - bleNavigationPromptLastClearAt < 0.2 { return }
        let protocolVersion = provider.protocolVersion
        let moduleProvider = (provider as? NiuBLEAuthorizedNavigationModuleProvider)
            ?? transport.compatibilityProvider
        let frames: [Data]?
        if let prompt, wantPrompt {
            if protocolVersion == 21 {
                frames = NiuBLENavigationPromptCodec.frames21(prompt, mtu: provider.mtu)
            } else if protocolVersion == 20, let moduleProvider, moduleProvider.isReady {
                frames = try? NiuBLENavigationPromptCodec.frames20(prompt) { header, block in
                    try moduleProvider.compatibilityProtectedFrame(header: header, plaintext: block)
                }
            } else {
                frames = nil
            }
        } else {
            let (hour, minute) = localHourMinuteForPrompt()
            if protocolVersion == 21 {
                frames = try? NiuBLENavigationPromptCodec.cleanupFrames(
                    protocolVersion: 21, hour: hour, minute: minute, protect: { _, _ in nil })
            } else if protocolVersion == 20, let moduleProvider, moduleProvider.isReady {
                frames = try? NiuBLENavigationPromptCodec.cleanupFrames(
                    protocolVersion: 20, hour: hour, minute: minute) { header, block in
                        try moduleProvider.compatibilityProtectedFrame(header: header, plaintext: block)
                    }
            } else {
                frames = nil
            }
        }
        guard let frames, !frames.isEmpty else { return }
        if wantPrompt {
            bleNavigationPromptLastSentAt = now
        } else {
            bleNavigationPromptLastClearAt = now
        }
        bleNavigationPromptWasActive = wantPrompt
        bleNavigationPromptSending = true
        bleNavigationPromptPendingFrames = frames
        bleNavigationPromptPendingIndex = 0
        bleNavigationPromptPendingToken &+= 1
        sendNextBLENavigationPromptFrame(transport: transport,
                                         token: bleNavigationPromptPendingToken)
    }

    private func sendNextBLENavigationPromptFrame(transport: NiuBLEProjectionNavigationTransport,
                                                  token: UInt64) {
        guard bleNavigationPromptSending, bleNavigationPromptPendingToken == token else { return }
        guard bleNavigationPromptPendingIndex < bleNavigationPromptPendingFrames.count else {
            bleNavigationPromptSending = false
            bleNavigationPromptPendingFrames = []
            bleNavigationPromptPendingIndex = 0
            return
        }
        let frame = bleNavigationPromptPendingFrames[bleNavigationPromptPendingIndex]
        bleNavigationPromptPendingIndex += 1
        do {
            try transport.sendCompatibilityFrame(frame) { [weak self, weak transport] result in
                DispatchQueue.main.async {
                    guard let self, let transport, self.bleNavigationPromptSending,
                          self.bleNavigationPromptPendingToken == token,
                          self.navigationTransport === transport else { return }
                    switch result {
                    case .success:
                        self.sendNextBLENavigationPromptFrame(transport: transport, token: token)
                    case .failure:
                        self.bleNavigationPromptSending = false
                        self.bleNavigationPromptPendingFrames = []
                        self.bleNavigationPromptPendingIndex = 0
                    }
                }
            }
        } catch {
            bleNavigationPromptSending = false
            bleNavigationPromptPendingFrames = []
            bleNavigationPromptPendingIndex = 0
        }
    }

    private func nextPhoto(_ id: UUID, chunks: Int, skipped: Bool = false) {
        guard livePhotoID == id, !liveReconnectActive else { return }
        let minimum = NiuPhotoField.interval.read()
        let baseMs = NiuPhotoField.delayMilliseconds(chunks: chunks,
                                                     minimum: minimum,
                                                     adaptive: NiuPhotoField.adaptive)
        var intervalMs: Int
        if NiuPhotoField.adaptiveTransfer {
            liveAdaptive.updateUpperQuality(NiuPhotoField.next.read())
            intervalMs = liveAdaptive.intervalMilliseconds(baseMilliseconds: baseMs,
                                                          forceFull: forceNextFrame)
        } else {
            intervalMs = baseMs
        }
        let selection = activeTransportSelection()
        let keepAliveInterval = selection?.profile.staticFrameKeepAliveIntervalMilliseconds ?? 2000
        if selection?.profile.staticFrameKeepAliveEnabled == true, lastFrameWasStatic {
            intervalMs = max(intervalMs, keepAliveInterval)
        }
        let interval = TimeInterval(intervalMs) / 1000
        let wait = max(skipped ? 0.05 : 0, lastCapture + interval - ProcessInfo.processInfo.systemUptime)
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in self?.capturePhoto(id) }
    }

    private func capturePhoto(_ id: UUID, firstFrame: CVPixelBuffer? = nil) {
        guard livePhotoID == id, !liveReconnectActive else { return }
        if guardVersionMismatchAllowsSending({ [weak self] in self?.capturePhoto(id) }) { return }
        guard !isDisposed, viewIfLoaded?.window != nil, !authorizedIntegration.isTransferActive,
              let provider = navigationProvider, provider === photoSource, isNavigationProviderLive(provider),
              let frame = firstFrame ?? currentProjectionFrameProvider?() else {
            let fallback = usesIndependentProjectionSource
                ? CWL("独立来源未运行或暂无新帧，已停止。")
                : CWL("当前 CarPlay 画面或授权通道不可用，已停止。")
            endLivePhotos(currentProjectionAvailabilityNote ?? fallback)
            return
        }
        if let refusal = imageSendRefusal() {
            endLivePhotos(CWL(refusal))
            return
        }
        let selection = activeTransportSelection()
        var profile = effectiveImageProfile(imageProfile, selection: selection)
        let videoFit: NiuBLEVideoFit? = usesIndependentProjectionSource ? nil : NiuPhotoField.videoFit
        liveAdaptive.updateUpperQuality(NiuPhotoField.next.read())
        liveAdaptive.updateUpperBytes(NiuPhotoField.limit.read())
        let configuredQuality = (lastPhoto == nil ? NiuPhotoField.first : .next).read()
        let forceFull = lastPhoto == nil || forceNextFrame || singleFrame || !NiuPhotoField.adaptiveTransfer
        let qualityPercent = forceFull ? configuredQuality : liveAdaptive.qualityForNextFrame()
        var adaptiveLimitApplied = false
        let effectiveMaxBytes = profile.maximumFileBytes
        if !forceFull {
            let target = liveAdaptive.byteTargetForNextFrame()
            if target < profile.maximumFileBytes {
                profile.maximumFileBytes = max(1024, min(NiuAdaptiveNavigationImageProfile.maximumImageBytes, target))
                adaptiveLimitApplied = profile.maximumFileBytes < effectiveMaxBytes
            }
        }
        let quality = Double(qualityPercent) / 100
        let hdNavigation = NiuPhotoField.hdNavigation
        let previousHdQuality = lastPhoto == nil ? nil : lastHdQuality
        lastCapture = ProcessInfo.processInfo.systemUptime
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let photo = autoreleasepool { () -> NiuBLEPreparedNavigationImage? in
                guard let image = NiuContinuousNavigationTestViewController.image(from: frame) else { return nil }
                return try? NiuAdaptiveNavigationImagePreparer.prepare(
                    image: image, profile: profile, initialQuality: quality, videoFit: videoFit,
                    hdNavigation: hdNavigation, previousHdQuality: previousHdQuality,
                    adaptiveFrame: !forceFull
                )
            }
            DispatchQueue.main.async {
                guard let self, self.livePhotoID == id else { return }
                guard let photo, photo.inspection.isCompatible else {
                    if adaptiveLimitApplied {
                        self.liveAdaptive.fallbackToUpperBytes()
                        self.appendDiagnosticLog(.photoStage("自适应单图目标过低，已回退用户上限并重试"))
                        self.capturePhoto(id)
                        return
                    }
                    self.endLivePhotos(CWL("图片压缩、格式或通道检查失败，已停止。"))
                    return
                }
                guard let source = self.navigationProvider, source === self.photoSource,
                      self.isNavigationProviderLive(source), !self.authorizedIntegration.isTransferActive else {
                    self.endLivePhotos(CWL("图片压缩、格式或通道检查失败，已停止。"))
                    return
                }
                let sameFrame = photo.jpegData == self.lastPhoto
                let keepAliveProfile = self.activeTransportSelection()?.profile
                let keepAliveRequested = keepAliveProfile?.staticFrameKeepAliveEnabled == true
                let keepAliveAllowed = NiuBLEStaticKeepAlivePolicy.shouldRepeat(
                    enabled: keepAliveRequested,
                    continuousProjection: self.livePhotoID != nil,
                    singleImageTest: self.singleFrame,
                    liveAuthorized: self.liveSessionController.state.isAuthorized && self.liveSessionBindingMatches(),
                    connectionReady: self.notificationPhase == .listening && self.connectedPeripheral?.state == .connected,
                    sourceFrameAvailable: true,
                    hasRecentValidFrame: self.lastPhoto != nil,
                    staticFrame: sameFrame,
                    intervalElapsed: true)
                if !self.forceNextFrame && NiuPhotoField.skipSame && sameFrame && !keepAliveAllowed {
                    if let refusal = self.imageSendRefusal() {
                        self.endLivePhotos(CWL(refusal))
                        return
                    }
                    self.lastFrameWasStatic = true
                    self.nextPhoto(id, chunks: 1, skipped: true)
                    return
                }
                if keepAliveAllowed && sameFrame && !self.lastFrameWasStatic {
                    self.appendDiagnosticLog(.photoStage("静止画面保活 · 重复最近有效帧"))
                }
                self.lastFrameWasStatic = keepAliveAllowed && sameFrame
                self.forceNextFrame = false
                self.preparedImage = photo
                self.imagePreviewView.image = UIImage(data: photo.jpegData)
                self.imagePreviewView.isHidden = false
                self.lastPhoto = photo.jpegData
                self.lastHdQuality = hdNavigation ? Int((photo.quality * 100).rounded()) : nil
                self.sendPreparedImageOnce()
                if !self.authorizedIntegration.isTransferActive && self.imagePreparationID == nil { self.endLivePhotos() }
            }
        }
    }

    private func preparePhotoEvidence() {
        photoReceiptBinding = nil
        photoReceiptKey = nil
        photoAuthorizationNotice = nil
        guard let binding = liveSessionController.context,
              let auth = liveSessionController.session?.authorizationProvider as? NiuKqiAuthorizationProvider else { return }
        let refusal = auth.photoRefusal(binding)
        appendDiagnosticLog(.photoStage(auth.photoDiagnostic(binding, refusal: refusal)))
        if let reason = refusal {
            photoAuthorizationNotice = reason
            return
        }
        let key = auth.photoReceiptKey(binding)
        photoReceiptKey = key
        photoReceiptBinding = binding
        if NiuPhotoCapability.recent(UserDefaults.standard.double(forKey: key), now: Date().timeIntervalSince1970) {
            appendDiagnosticLog(.photoStage("蓝牙图片 · 该仪表近 30 天有完整分片回执记录，仅供参考"))
        }
    }

    private func recordPhotoReceipt() {
        guard windPhotoEnabled, let key = photoReceiptKey, let binding = photoReceiptBinding,
              liveSessionController.context == binding, liveSessionController.state.isAuthorized,
              liveSessionBindingMatches(),
              let auth = liveSessionController.session?.authorizationProvider as? NiuKqiAuthorizationProvider
        else { return }
        let liveID = livePhotoContinuityID()
        guard auth.livePhotoRefusal(binding, livePhotoID: liveID, singleFrame: liveID == nil,
                                    protectedDataAvailable: UIApplication.shared.isProtectedDataAvailable) == nil
        else { return }
        photoReceiptKey = nil
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: key)
        appendDiagnosticLog(.photoStage("蓝牙图片 · 本次会话首次收到完整分片回执，不代表仪表已显示"))
    }

    private func invalidatePhotoContinuity() {
        (liveSessionController.session?.authorizationProvider as? NiuKqiAuthorizationProvider)?
            .invalidatePhotoContinuity()
    }

    private func invalidateHotspotContinuity() {
        (liveSessionController.session?.authorizationProvider as? NiuKqiAuthorizationProvider)?
            .invalidateHotspotContinuity()
    }

    private func livePhotoContinuityID() -> UUID? {
        guard !singleFrame, let provider = navigationProvider, photoSource === provider,
              (provider as AnyObject) === liveAttachedNavigationSource,
              isNavigationProviderLive(provider) else { return nil }
        return livePhotoID
    }

    private func imageSendRefusal() -> String? {
        // The network path never calls this guard. Independent diagnostic adapters keep their own authorization.
        guard windPhotoEnabled || (navigationProvider as? NiuBLEAuthorizedNavigationModuleProvider)?.usesWindChannel == true
            else { return nil }
        guard liveSessionController.state.isAuthorized, liveSessionBindingMatches(),
              let binding = liveSessionController.context,
              let auth = liveSessionController.session?.authorizationProvider as? NiuKqiAuthorizationProvider
            else { return NiuPhotoCapability.changed }
        guard let provider = navigationProvider, isNavigationProviderLive(provider),
              (provider as AnyObject) === liveAttachedNavigationSource else {
            auth.invalidatePhotoContinuity()
            return CWL("蓝牙图片通道未就绪或已被其他会话占用")
        }
        let liveID: UUID? = (!singleFrame && photoSource === provider) ? livePhotoID : nil
        if let refusal = auth.livePhotoRefusal(binding, livePhotoID: liveID, singleFrame: liveID == nil,
                                               protectedDataAvailable: UIApplication.shared.isProtectedDataAvailable) {
            return refusal
        }
        return nil
    }

    private func sendPreparedImageOnce() {
        if guardVersionMismatchAllowsSending({ [weak self] in self?.sendPreparedImageOnce() }) { return }
        guard imagePreparationID == nil, !authorizedIntegration.isTransferActive,
              !v21SlowFirstPhotoPending else {
            appendDiagnosticLog(.photoStage(NiuPhotoCapability.busy))
            imageStatusLabel.text = CWL(NiuPhotoCapability.busy)
            return
        }
        guard let image = preparedImage else { return }
        if let refusal = imageSendRefusal() {
            appendDiagnosticLog(.photoStage(refusal))
            endLivePhotos(CWL(refusal))
            return
        }
        guard image.inspection.isCompatible else {
            imageStatusLabel.text = CWL("图片发送已阻止（文件格式问题）：{1} 未发送。", [String(describing: (image.inspection.reason ?? image.inspection.detail))])
            appendDiagnosticLog(.test(kind: .navigationImage, state: .unavailable, packets: 0,
                                      bytes: image.byteCount))
            updateImageTransferControls(preserveStatus: true)
            return
        }
        let selection = activeTransportSelection()
        let effectiveProfile = effectiveImageProfile(imageProfile, selection: selection)
        guard image.byteCount <= effectiveProfile.maximumFileBytes else {
            imageStatusLabel.text = CWL("图片发送已阻止：图片 {1} 字节超过当前投屏方式上限 {2} 字节，未发送。",
                                        [String(describing: (image.byteCount)),
                                         String(describing: (effectiveProfile.maximumFileBytes))])
            updateImageTransferControls(preserveStatus: true)
            return
        }
        let readiness = authorizedIntegration.imageReadiness(effectiveProfile,
                                                              fileChecksumPolicy: authorizedFileChecksumPolicy)
        guard readiness.usableBytes != nil else {
            imageStatusLabel.text = CWL("图片发送不可用（发送通道问题，非文件格式）：{1} 未发送。", [String(describing: (readiness.detail))])
            appendDiagnosticLog(.test(kind: .navigationImage, state: .unavailable, packets: 0,
                                      bytes: image.byteCount))
            updateImageTransferControls(preserveStatus: true)
            return
        }
        if let provider = navigationProvider as? NiuBLEAuthorizedNavigationModuleProvider,
           let selection {
            applyV21NavigationLifecycle(for: selection.profile, provider: provider)
        }
        if let provider = navigationProvider as? NiuBLEAuthorizedNavigationModuleProvider {
            let playFastPath = selection?.effective == .compatible
                && provider.protocolVersion == 20
                && NiuPhotoModel.current == .play
                && (windPhotoEnabled || provider.usesWindChannel)
            if !playFastPath {
                let id = UUID()
                imagePreparationID = id
                waitForPhotoPreparation(id, provider: provider, epoch: connectionEpoch,
                                        deadline: ProcessInfo.processInfo.systemUptime + 4, previous: nil)
                return
            }
        }
        transmitPreparedImage(image)
    }

    private func waitForPhotoPreparation(_ id: UUID, provider: NiuBLEAuthorizedNavigationModuleProvider,
                                         epoch: Int, deadline: TimeInterval, previous: String?) {
        guard imagePreparationID == id else { return }
        func stop(_ reason: String) {
            imagePreparationID = nil
            provider.cancelPhotoPreparation()
            appendDiagnosticLog(.photoStage(reason))
            endLivePhotos(CWL(reason))
        }
        guard !isDisposed, viewIfLoaded?.window != nil, connectionEpoch == epoch,
              navigationProvider === provider, isNavigationProviderLive(provider),
              !authorizedIntegration.isTransferActive, let image = preparedImage else {
            stop(CWL("车辆会话已变化，未发送图片"))
            return
        }
        guard ProcessInfo.processInfo.systemUptime < deadline else {
            stop((previous ?? CWL("导航准备")) + CWL("超时，未发送图片"))
            return
        }
        if let reason = provider.pollPhotoPreparation() {
            guard provider.isPreparingPhoto else { stop(reason); return }
            if previous != reason {
                appendDiagnosticLog(.photoStage(reason))
                imageStatusLabel.text = CWL(reason)
                updateImageTransferControls(preserveStatus: true)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                self?.waitForPhotoPreparation(id, provider: provider, epoch: epoch,
                                              deadline: deadline, previous: reason)
            }
            return
        }
        guard imagePreparationID == id else { return }
        guard connectionEpoch == epoch, navigationProvider === provider, isNavigationProviderLive(provider) else {
            stop(CWL("车辆会话已变化，未发送图片"))
            return
        }
        imagePreparationID = nil
        if previous != nil { appendDiagnosticLog(.photoStage("导航准备完成")) }
        transmitPreparedImage(image)
        if !authorizedIntegration.isTransferActive && livePhotoID != nil { endLivePhotos() }
    }

    private func imageProfileVersionForLog() -> Int {
        navigationProvider?.protocolVersion ?? 0
    }

    private func isV21SlowPhotoPath() -> Bool {
        guard windPhotoEnabled,
              let provider = navigationProvider as? NiuBLEAuthorizedNavigationModuleProvider else { return false }
        guard (activeTransportSelection()?.effective ?? .standard) == .standard else { return false }
        return provider.usesWindChannel
            && NiuBLEV21SlowSchedule.supports(model: NiuPhotoModel.current,
                                              protocolVersion: provider.protocolVersion)
    }

    private func armV21SlowPhotoSessionIfNeeded() {
        resetV21SlowPhotoSession()
        guard isV21SlowPhotoPath() else { return }
        v21SlowSession.begin(at: ProcessInfo.processInfo.systemUptime)
    }

    private func resetV21SlowPhotoSession() {
        v21SlowFirstPhotoToken &+= 1
        v21SlowFirstPhotoWork?.cancel()
        v21SlowFirstPhotoWork = nil
        v21SlowFirstPhotoPending = false
        v21SlowSession.reset()
    }

    @discardableResult
    private func deferV21SlowFirstPhotoIfNeeded(_ image: NiuBLEPreparedNavigationImage) -> Bool {
        guard v21SlowSession.initialDelayPending else { return false }
        guard isV21SlowPhotoPath() else {
            v21SlowSession.reset()
            return false
        }
        let now = ProcessInfo.processInfo.systemUptime
        let remaining = v21SlowSession.initialDelayRemaining(at: now)
        if remaining <= 0 {
            _ = v21SlowSession.consumeInitialDelayIfDue(at: now)
            return false
        }
        guard v21SlowFirstPhotoWork == nil,
              let provider = navigationProvider as? NiuBLEAuthorizedNavigationModuleProvider else {
            _ = v21SlowSession.consumeInitialDelayIfDue(at: now)
            return false
        }
        v21SlowFirstPhotoPending = true
        v21SlowFirstPhotoToken &+= 1
        let token = v21SlowFirstPhotoToken
        let epoch = connectionEpoch
        let binding = liveSessionController.context
        let liveID = livePhotoID
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.v21SlowFirstPhotoWork = nil
            guard self.v21SlowFirstPhotoToken == token, self.v21SlowFirstPhotoPending,
                  !self.isDisposed, self.connectionEpoch == epoch,
                  self.liveSessionController.state.isAuthorized,
                  self.liveSessionBindingMatches(),
                  self.liveSessionController.context == binding,
                  self.livePhotoID == liveID,
                  self.imagePreparationID == nil,
                  !self.authorizedIntegration.isTransferActive,
                  let current = self.navigationProvider as? NiuBLEAuthorizedNavigationModuleProvider,
                  current === provider, self.isNavigationProviderLive(current),
                  self.isV21SlowPhotoPath() else {
                if self.v21SlowFirstPhotoToken == token {
                    self.v21SlowFirstPhotoPending = false
                    self.v21SlowSession.reset()
                    self.updateImageTransferControls(preserveStatus: true)
                }
                return
            }
            let currentNow = ProcessInfo.processInfo.systemUptime
            self.v21SlowFirstPhotoPending = false
            if self.v21SlowSession.initialDelayRemaining(at: currentNow) > 0 {
                _ = self.deferV21SlowFirstPhotoIfNeeded(image)
                return
            }
            _ = self.v21SlowSession.consumeInitialDelayIfDue(at: currentNow)
            self.transmitPreparedImage(image)
        }
        v21SlowFirstPhotoWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + remaining, execute: work)
        updateImageTransferControls(preserveStatus: true)
        return true
    }

    private func transmitPreparedImage(_ image: NiuBLEPreparedNavigationImage) {
        if guardVersionMismatchAllowsSending({ [weak self] in self?.transmitPreparedImage(image) }) { return }
        // Navigation preparation is asynchronous. A vehicle change while waiting invalidates the grant.
        if let refusal = imageSendRefusal() {
            appendDiagnosticLog(.photoStage(refusal))
            endLivePhotos(CWL(refusal))
            return
        }
        let selection = activeTransportSelection()
        let effectiveProfile = effectiveImageProfile(imageProfile, selection: selection)
        if deferV21SlowFirstPhotoIfNeeded(image) { return }
        liveTransferStartedAt = ProcessInfo.processInfo.systemUptime
        if case .ready(let usable) = authorizedIntegration.imageReadiness(
            effectiveProfile, fileChecksumPolicy: authorizedFileChecksumPolicy) {
            let taskMTU = (navigationProvider as? NiuBLENavigationTaskLimits)?.navigationTaskMTU
            let attachMTU = navigationProvider?.mtu ?? 0
            let source = taskMTU.map { CWL("任务 MTU {1}（iOS 任务层）", [String($0)]) }
                ?? CWL("ATT MTU {1}（GATT 观测）", [String(attachMTU)])
            let observed = connectedPeripheral?.maximumWriteValueLength(for: .withResponse) ?? 0
            let strategyName = selection?.effective.title ?? NiuBLETransportStrategy.standard.title
            appendDiagnosticLog(.photoStage(
                "图片预算 · 协议 v\(imageProfileVersionForLog()) · 策略 \(strategyName) · \(source) · 净载荷 \(usable) 字节 · 用户上限 \(effectiveProfile.userPayloadLimit) 字节 · GATT写入观测上限 \(observed) 字节"))
        }
        let compatibilityModel: NiuPhotoModel? = windPhotoEnabled ? NiuPhotoModel.current : nil
        let compatibilityPersistent = compatibilityModel != nil && livePhotoID != nil && !singleFrame
        let compatibilityAdaptive = NiuPhotoField.adaptive
        let compatibilityMinimumInterval = NiuPhotoField.interval.read()
        let receiptTimeoutMilliseconds = selection?.profile.businessReceiptTimeoutMilliseconds
            ?? settings.busyTimeoutMilliseconds
        let receiptTimeout = max(0.2, TimeInterval(receiptTimeoutMilliseconds) / 1000)
        do {
            try authorizedIntegration.sendImage(image,
                                                profile: effectiveProfile,
                                                acknowledgementTimeout: receiptTimeout,
                                                requireCompatibleHeader: true,
                                                fileChecksumPolicy: authorizedFileChecksumPolicy,
                                                now: ProcessInfo.processInfo.systemUptime,
                                                photoModel: compatibilityModel,
                                                persistentCompatibilitySession: compatibilityPersistent,
                                                compatibilityIntervalProvider: { chunks in
                NiuPhotoField.delayMilliseconds(chunks: chunks,
                                                minimum: compatibilityMinimumInterval,
                                                adaptive: compatibilityAdaptive)
            },
                                                transportProfile: selection?.profile,
                                                transportStrategy: selection?.effective)
        } catch {
            imageStatusLabel.text = CWL("图片发送未开始：{1}", [String(describing: error)])
            appendDiagnosticLog(.test(kind: .navigationImage, state: .unavailable, packets: 0,
                                      bytes: image.byteCount))
            updateImageTransferControls(preserveStatus: true)
            return
        }
        if authorizedIntegration.isCompatibilityTransferActive {
            liveCompatibilityModel = compatibilityModel
            let strategyNote = selection?.effective == .compatible
                ? "策略 兼容·\(selection?.resolution.requested.title ?? NiuBLETransportStrategy.automatic.title)"
                : "策略 兼容"
            appendDiagnosticLog(.photoStage(
                "兼容调度发送 · \(strategyNote) · 协议 v\(imageProfileVersionForLog()) · JPEG \(image.byteCount) 字节 · " +
                    "\(authorizedIntegration.compatibilityTransferChunkCount) 片 · 净载荷 \(authorizedIntegration.compatibilityTransferPayloadBudget) 字节 · " +
                    "持续会话=\(compatibilityPersistent ? "是" : "否") · 回执 待确认"))
        }
        appendDiagnosticLog(.test(kind: .navigationImage, state: .started, packets: 0,
                                  bytes: image.byteCount))
        pendingOutputJPEG = image.jpegData
        imageTransferGeneration += 1
        scheduleImageTransferTick(generation: imageTransferGeneration)
        updateImageTransferControls()
    }

    private func scheduleImageTransferTick(generation: Int) {
        imageTransferTimer?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.isDisposed, self.imageTransferGeneration == generation else { return }
            guard self.authorizedIntegration.isTransferActive else {
                self.finishImageTransfer()
                return
            }
            _ = self.authorizedIntegration.tick(now: ProcessInfo.processInfo.systemUptime)
            if self.authorizedIntegration.isTransferActive {
                if self.authorizedIntegration.isCompatibilityTransferActive {
                    self.imageStatusLabel.text = CWL("兼容调度发送中 · {1}", [String(describing: (self.authorizedIntegration.compatibilityStage))])
                } else {
                    let stage = self.authorizedIntegration.lastControlStage
                    self.imageStatusLabel.text = stage == .ready
                        ? CWL("图片传输中，等待仪表分片确认")
                        : CWL(stage.label)
                }
                self.scheduleImageTransferTick(generation: generation)
            } else {
                self.finishImageTransfer()
            }
        }
        imageTransferTimer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: work)
    }

    private func evaluateAutoSwitchAfterFailure(result: NiuBLETransferResult,
                                                selection: ActiveTransportSelection?,
                                                session: LiveTransportSession?) -> NiuBLEAutoSwitchDecision? {
        guard !result.completed, !result.cancelled else { return nil }
        let evidence = authorizedIntegration.lastReceiptTimeoutEvidence
        let isTimeout: Bool = {
            guard let error = result.error else { return false }
            if case .acknowledgementTimeout = error { return true }
            return false
        }()
        let compatibleFailure = result.compatibility && result.compatibilityFailureKind.map {
            $0 == .systemWrite || $0 == .explicitRejection
        } == true
        guard isTimeout || evidence?.timedOut == true || compatibleFailure else { return nil }
        let provider = navigationProvider
        let live = provider?.protocolVersion ?? 0
        let authorized = liveSessionController.state.isAuthorized &&
            liveSessionBindingMatches() &&
            notificationPhase == .listening &&
            connectedPeripheral?.state == .connected &&
            imageSendRefusal() == nil
        let unchanged: Bool = {
            guard let session, let provider, let selection else { return false }
            return session.protocolVersion == live &&
                provider.protocolVersion == live &&
                session.model == NiuPhotoModel.current &&
                session.deviceDigest == connectedDeviceHash &&
                session.peerIdentifier == connectedPeripheral?.identifier &&
                selection.profile.protocolVersion == live
        }()
        return NiuBLEAutoSwitchPolicy.decide(
            requestedStrategy: selection?.resolution.requested ?? .standard,
            switchEnabled: selection?.profile.autoSwitchOnReceiptTimeout == true,
            liveProtocolVersion: live,
            currentStrategy: selection?.effective ?? .standard,
            continuousProjection: livePhotoID != nil,
            singleImageTest: singleFrame || presentationMode == .singleImageTest,
            authorizedAndConnected: authorized,
            manualStop: result.cancelled,
            protocolAndDeviceUnchanged: unchanged,
            alreadySwitchedThisStart: liveAutoSwitchConsumed,
            error: result.error,
            evidence: evidence,
            compatibleTransportFailure: compatibleFailure)
    }

    @discardableResult
    private func performAutoSwitch(decision: NiuBLEAutoSwitchDecision,
                                   result: NiuBLETransferResult) -> Bool {
        guard decision.shouldSwitch,
              let target = decision.targetStrategy,
              target != .automatic,
              !liveAutoSwitchConsumed,
              presentationMode != .singleImageTest,
              let session = liveTransportSession,
              let selection = activeTransportSelection(),
              selection.resolution.requested == .automatic,
              selection.effective != target,
              let provider = navigationProvider,
              isNavigationProviderLive(provider),
              session.protocolVersion == provider.protocolVersion,
              session.deviceDigest == connectedDeviceHash,
              session.peerIdentifier == connectedPeripheral?.identifier,
              connectedPeripheral?.state == .connected,
              notificationPhase == .listening,
              liveSessionController.state.isAuthorized,
              liveSessionBindingMatches(),
              imageSendRefusal() == nil,
              let id = livePhotoID,
              !singleFrame,
              !liveReconnectActive else { return false }
        imageTransferTimer?.cancel()
        imageTransferTimer = nil
        imageTransferGeneration += 1
        pendingOutputJPEG = nil
        if authorizedIntegration.isTransferActive { authorizedIntegration.stop() }
        authorizedIntegration.endCompatibilitySession(reason: CWL("自动切换投屏方式"))
        (provider as? NiuBLEAuthorizedNavigationModuleProvider)?.cancelActivePhotoControl()
        invalidateNavigationTransport()
        rebuildNavigationTransport()
        guard navigationTransport != nil,
              let replacement = self.navigationProvider,
              isNavigationProviderLive(replacement),
              replacement.protocolVersion == session.protocolVersion else {
            endLivePhotos(CWL("自动切换未成功：写入通道重建失败，已停止。"))
            return false
        }
        liveAutoSwitchConsumed = true
        liveAutoSwitchOverrideStrategy = target
        liveAutoSwitchOverrideProtocol = session.protocolVersion
        lastPhoto = nil
        forceNextFrame = true
        lastFrameWasStatic = false
        let failureStage = result.failureStage ?? CWL("图片确认")
        appendDiagnosticLog(.photoStage(
            "投屏自动切换 · 实连 v\(session.protocolVersion) · 策略 自动→\(target.title) · 阶段 \(failureStage) · \(result.chunkCount) 片 / \(result.byteCount) 字节 · 原因 \(decision.message) · 回执 未确认 · 本次启动仅一次"))
        imageStatusLabel.text = target == .compatible
            ? CWL("图片业务回执超时，已自动切换为同协议兼容模式（仅本次启动一次，不记为已确认）。")
            : CWL("兼容模式真实传输失败，已自动切换为同协议标准模式（仅本次启动一次），将重新发送当前图片等待仪表确认。")
        updateImageTransferControls(preserveStatus: true)
        nextPhoto(id, chunks: result.chunkCount)
        return true
    }

    private func finishImageTransfer() {
        imageTransferTimer?.cancel()
        imageTransferTimer = nil
        imageTransferGeneration += 1
        let sent = pendingOutputJPEG
        pendingOutputJPEG = nil
        guard let result = authorizedIntegration.lastResult else {
            endLivePhotos()
            updateImageTransferControls()
            return
        }
        let traceSummary = NiuBLEProjectionTransferDiagnostics.summary(
            trace: authorizedIntegration.trace,
            byteCount: result.byteCount,
            chunkCount: result.chunkCount)
        let selectionAtFinish = activeTransportSelection()
        let sessionAtFinish = liveTransportSession
        let strategyLabel = selectionAtFinish?.effective.title ?? NiuBLETransportStrategy.standard.title
        let compatibility = result.compatibility
        if result.cancelled {
            imageStatusLabel.text = compatibility
                ? CWL("兼容调度已取消：{1} 字节已停止，未继续写入。", [String(describing: (result.byteCount))])
                : CWL("图片传输已取消：{1} 字节已停止，未继续写入。", [String(describing: (result.byteCount))])
            appendDiagnosticLog(.test(kind: .navigationImage, state: .cancelled,
                                      packets: result.chunkCount, bytes: result.byteCount))
            appendDiagnosticLog(.photoStage(
                "投屏传输取消 · 实连 v\(imageProfileVersionForLog()) · 策略 \(strategyLabel) · 阶段 已停止 · \(result.chunkCount) 片 / \(result.byteCount) 字节 · 回执 未确认" +
                    (compatibility ? " · " + (result.compatibilityReason ?? result.failureStage ?? "已停止") : "")))
            appendDiagnosticLog(.photoStage(traceSummary))
        } else if result.completed {
            if !compatibility || result.businessConfirmed {
                if let sent, sent.count == result.byteCount, result.chunkCount > 0 { recordPhotoReceipt() }
            }
            let completedAt = ProcessInfo.processInfo.systemUptime
            let elapsedMs = Int(max(0, (completedAt - lastCapture) * 1000))
            let confirmMs = liveTransferStartedAt > 0
                ? Int(max(0, (completedAt - liveTransferStartedAt) * 1000))
                : elapsedMs
            let retransmits = NiuBLEProjectionRetransmitCounter.chunkCount(in: authorizedIntegration.trace)
            let confirmedBytes = sent?.count ?? result.byteCount
            if livePhotoID != nil, !singleFrame, (!compatibility || result.businessConfirmed) {
                if NiuPhotoField.adaptiveTransfer {
                    liveAdaptive.updateUpperQuality(NiuPhotoField.next.read())
                    liveAdaptive.updateUpperBytes(NiuPhotoField.limit.read())
                    liveAdaptive.record(durationMilliseconds: max(0, confirmMs),
                                        retransmits: retransmits,
                                        bytes: confirmedBytes)
                }
                let targetBytes = NiuPhotoField.adaptiveTransfer
                    ? liveAdaptive.byteTargetForNextFrame()
                    : NiuPhotoField.limit.read()
                liveStats.record(completedAtMilliseconds: Int(completedAt * 1000),
                                 bytes: confirmedBytes,
                                 durationMilliseconds: max(0, confirmMs),
                                 retransmits: retransmits,
                                 chunks: result.chunkCount,
                                 targetBytes: targetBytes)
            }
            liveTransferStartedAt = 0
            if compatibility {
                if let sent, sent.count == result.byteCount, !isDisposed,
                   connectedPeripheral != nil, result.businessConfirmed {
                    onConfirmedJPEG?(sent)
                }
                let receipt = result.businessConfirmed
                    ? CWL("已收到完整业务回执")
                    : CWL("已发送但未收到完整业务回执（不代表仪表已显示，不记录为已确认）")
                if livePhotoID != nil {
                    appendDiagnosticLog(.photoStage(
                        "连续图片兼容调度写入完成 · 实连 v\(imageProfileVersionForLog()) · 策略 \(strategyLabel) · \(sent?.count ?? result.byteCount) 字节 · \(result.chunkCount) 片 · 净载荷 \(result.payloadBudget) 字节 · \(receipt) · 总耗时 \(elapsedMs) ms"))
                } else {
                    appendDiagnosticLog(.photoStage(
                        "兼容调度写入完成 · 实连 v\(imageProfileVersionForLog()) · 策略 \(strategyLabel) · \(result.byteCount) 字节 · \(result.chunkCount) 片 · \(receipt) · 总耗时 \(elapsedMs) ms"))
                }
                imageStatusLabel.text = CWL("兼容调度写入完成：{1} 分片 / {2} 字节 · {3}。", [String(describing: (result.chunkCount)), String(describing: (result.byteCount)), String(describing: (receipt))])
                if let hint = (navigationProvider as? NiuBLEAuthorizedNavigationModuleProvider)?.photoNavigationHint {
                    imageStatusLabel.text = (imageStatusLabel.text ?? "") + "\n" + hint
                }
            } else {
                if let sent, sent.count == result.byteCount, !isDisposed, connectedPeripheral != nil {
                    onConfirmedJPEG?(sent)
                    if livePhotoID != nil {
                        let adaptiveNote = NiuPhotoField.adaptiveTransfer
                            ? CWL(" · 自适应 Q{1} · 目标 {2} 字节 · 退避 {3} ms", [String(describing: (liveAdaptive.quality)), String(describing: (liveAdaptive.byteTargetForNextFrame())), String(describing: (liveAdaptive.backoffMilliseconds))])
                            : ""
                        appendDiagnosticLog(.photoStage(
                            "连续图片已确认 · 实连 v\(imageProfileVersionForLog()) · 策略 \(strategyLabel) · \(sent.count) 字节 · \(result.chunkCount) 片 · 净载荷 \(result.payloadBudget) 字节 · 回执 已确认 \(confirmMs) ms · 重传 \(retransmits) 片 · 总耗时 \(elapsedMs) ms\(adaptiveNote)"))
                    }
                }
                var standardStatus = CWL("图片传输成功：仪表已确认全部 {1} 分片 / {2} 字节（传输确认不代表仪表已显示）。", [String(describing: (result.chunkCount)), String(describing: (result.byteCount))])
                if let hint = (navigationProvider as? NiuBLEAuthorizedNavigationModuleProvider)?.photoNavigationHint {
                    standardStatus += "\n" + hint
                }
                imageStatusLabel.text = standardStatus
            }
            appendDiagnosticLog(.photoStage(traceSummary))
            appendDiagnosticLog(.test(kind: .navigationImage, state: .succeeded,
                                      packets: result.chunkCount, bytes: result.byteCount))
        } else {
            liveTransferStartedAt = 0
            let switchDecision = evaluateAutoSwitchAfterFailure(result: result,
                                                                selection: selectionAtFinish,
                                                                session: sessionAtFinish)
            if let switchDecision, switchDecision.shouldSwitch,
               performAutoSwitch(decision: switchDecision, result: result) {
                return
            }
            var autoSwitchHint = ""
            if let switchDecision {
                if switchDecision.shouldSwitch {
                    autoSwitchHint = "\n" + CWL("自动切换未执行：执行前授权、连接或通道校验未通过，已按原失败停止。")
                    appendDiagnosticLog(.photoStage(
                        "自动切换未执行 · 实连 v\(imageProfileVersionForLog()) · 策略 \(strategyLabel) · 阶段 回执超时 · \(result.chunkCount) 片 / \(result.byteCount) 字节 · 原因 执行前校验未通过 · 回执 未确认"))
                } else {
                    autoSwitchHint = "\n" + switchDecision.message
                    appendDiagnosticLog(.photoStage(
                        "自动切换未执行 · 实连 v\(imageProfileVersionForLog()) · 策略 \(strategyLabel) · 阶段 回执超时 · \(result.chunkCount) 片 / \(result.byteCount) 字节 · 原因 \(switchDecision.message) · 回执 未确认"))
                }
            }
            let reason: String
            if compatibility {
                let stage = result.failureStage ?? CWL("发送")
                let detail = result.compatibilityReason ?? CWL("未收到业务确认")
                reason = CWL("兼容调度失败 · 阶段：{1} · {2}", [String(describing: (stage)), String(describing: (detail))])
                appendDiagnosticLog(.photoStage("实连 v\(imageProfileVersionForLog()) · 策略 \(strategyLabel) · " + reason + " · \(result.chunkCount) 片 / \(result.byteCount) 字节 · 回执 未确认"))
                imageStatusLabel.text = CWL("兼容调度失败：阶段 {1} · {2} · {3} 字节。已停止。", [String(describing: (stage)), String(describing: (detail)), String(describing: (result.byteCount))])
            } else {
                reason = result.error.map(NiuPhotoCapability.failure) ?? CWL("未获得全部确认")
                appendDiagnosticLog(.photoStage("实连 v\(imageProfileVersionForLog()) · 策略 \(strategyLabel) · 阶段 图片确认 · \(result.chunkCount) 片 / \(result.byteCount) 字节 · 原因 \(reason) · 回执 未确认"))
                imageStatusLabel.text = CWL("图片传输失败：{1} · {2} 分片 / {3} 字节。已停止。{4}", [String(describing: (reason)), String(describing: (result.chunkCount)), String(describing: (result.byteCount)), autoSwitchHint])
            }
            appendDiagnosticLog(.photoStage(traceSummary))
            appendDiagnosticLog(.test(kind: .navigationImage, state: .failed,
                                      packets: result.chunkCount, bytes: result.byteCount))
            let linkLost = connectedPeripheral == nil ||
                connectedPeripheral?.state != .connected ||
                notificationPhase != .listening
            if linkLost && startLiveReconnectAfterUnexpectedLoss() {
                return
            }
            if linkLost && livePhotoID != nil && !singleFrame && NiuPhotoField.autoReconnect {
                endLivePhotos(CWL("蓝牙意外断开，自动重连不可用，请手动重试。"))
                updateImageTransferControls(preserveStatus: true)
                return
            }
        }
        if let id = livePhotoID {
            if result.completed && !result.cancelled && !singleFrame {
                nextPhoto(id, chunks: result.chunkCount)
            } else { endLivePhotos() }
        }
        updateImageTransferControls(preserveStatus: true)
    }

    /// Explicit user stop only: after the current photo is cancelled, submit at most one
    /// stop field write when the grant and live session ownership are still valid.
    private func requestGracefulPhotoNavigationExit() {
        guard !isDisposed, notificationPhase == .listening,
              liveSessionController.state.isAuthorized, liveSessionBindingMatches(),
              imageSendRefusal() == nil,
              let provider = navigationProvider as? NiuBLEAuthorizedNavigationModuleProvider,
              isNavigationProviderLive(provider) else { return }
        provider.requestPhotoNavigationExit()
    }

    private func stopImageTransfer(allowNavigationExit: Bool = false) {
        let hadPhotoSession = livePhotoID != nil || imagePreparationID != nil ||
            authorizedIntegration.isTransferActive
        let shouldExitNavigation = allowNavigationExit && hadPhotoSession
        resetV21SlowPhotoSession()
        photoAutoStart.cancel()
        imageTransferGeneration += 1
        imageTransferTimer?.cancel()
        imageTransferTimer = nil
        if imagePreparationID != nil {
            imagePreparationID = nil
            (navigationProvider as? NiuBLEAuthorizedNavigationModuleProvider)?.cancelPhotoPreparation()
            endLivePhotos(CWL("图片准备已取消。"))
        }
        if livePhotoID != nil { endLivePhotos(CWL("连续发送已停止。")) }
        resetLiveTransportSession(clearAutoSwitch: true)
        guard authorizedIntegration.isTransferActive else {
            if shouldExitNavigation { requestGracefulPhotoNavigationExit() }
            updateImageTransferControls(preserveStatus: true)
            return
        }
        authorizedIntegration.stop()
        if shouldExitNavigation { requestGracefulPhotoNavigationExit() }
        finishImageTransfer()
    }

    private func handleIntegrationNotification(_ data: Data,
                                               from provider: NiuBLEAuthorizedNavigationProvider) {
        guard authorizedIntegration.isTransferActive,
              let ackSource = provider as? NiuBLEAuthorizedNavigationAckSource,
              let transport = navigationTransport else { return }
        let now = ProcessInfo.processInfo.systemUptime
        authorizedIntegration.recordControlStage(at: now)
        if let retransmitSource = provider as? NiuBLEAuthorizedNavigationRetransmitAckSource,
           let chunkAcknowledgement = retransmitSource.parseNavigationRetransmitAcknowledgement(
                data, sessionToken: transport.sessionToken) {
            do {
                try authorizedIntegration.receiveChunkAcknowledgement(chunkAcknowledgement,
                                                                      now: now)
            } catch {
                // The integration fails closed; the outcome is reported below.
            }
            if !authorizedIntegration.isTransferActive {
                finishImageTransfer()
            }
            return
        }
        guard let acknowledgement = ackSource.parseNavigationAcknowledgement(
                data, sessionToken: transport.sessionToken) else { return }
        do {
            try authorizedIntegration.receive(acknowledgement, now: now)
            appendDiagnosticLog(.acknowledgement(group: Int(acknowledgement.confirmedThroughIndex),
                                                 missing: acknowledgement.missingIndices.count))
        } catch {
            // The integration fails closed; the outcome is reported below.
        }
        if !authorizedIntegration.isTransferActive {
            finishImageTransfer()
        }
    }

    // MARK: Navigation field tests

    private func navigationInputChanged() {
        navigationAssembly = nil
        navigationPreviewLabel.text = nil
        let compact = localNavigationCapability == .compact
        navigationExtendedRows.forEach { $0.isHidden = compact }
    }

    private func currentNavigationStep() -> NiuNavigationStep? {
        func number(_ field: UITextField) -> Int? {
            let text = field.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !text.isEmpty, let value = Int(text) else { return nil }
            return value
        }
        guard let code = number(navigationCodeField),
              let metres = number(navigationMetersField) else { return nil }
        return NiuNavigationStep(
            maneuverCode: code,
            remainingMetres: metres,
            tripProgressPercent: number(navigationProgressField) ?? 0,
            remainingDecametres: number(navigationRemainingField) ?? 0,
            etaHour: number(navigationHourField) ?? 0,
            etaMinute: number(navigationMinuteField) ?? 0,
            nextRoad: navigationRoadField.text ?? "")
    }

    private var localNavigationFamily: NiuNavigationFamily {
        let families = NiuNavigationFamily.allCases
        let index = max(0, min(navigationFamilyControl.selectedSegmentIndex, families.count - 1))
        return families[index]
    }

    private var localNavigationCapability: NiuNavigationCapability {
        navigationCapabilityControl.selectedSegmentIndex == 0 ? .compact : .full
    }

    private func assembleLocalNavigation() -> NiuNavigationAssembly? {
        guard let step = currentNavigationStep() else {
            navigationTestStatusLabel.text = CWL("请输入数字：转向码与剩余米数为必填，其余留空按 0 处理。")
            return nil
        }
        do {
            let assembly = try NiuNavigationAssembler.assemble(step: step,
                                                               family: localNavigationFamily,
                                                               capability: localNavigationCapability)
            navigationAssembly = assembly
            navigationPreviewLabel.text = assembly.summary
            return assembly
        } catch {
            navigationAssembly = nil
            navigationPreviewLabel.text = nil
            navigationTestStatusLabel.text = CWL("本地校验失败：{1}", [String(describing: error)])
            return nil
        }
    }

    private func runLocalNavigationAssembly() {
        guard let assembly = assembleLocalNavigation() else { return }
        let bytes = assembly.fields.reduce(0) { $0 + $1.key.utf8.count + $1.value.utf8.count }
        navigationTestStatusLabel.text = CWL("本地组装成功：{1} · {2} · {3} 字段 · {4} 字节（仅预览，未发送）", [String(describing: (assembly.family.title)), String(describing: (assembly.capability.title)), String(describing: (assembly.fields.count)), String(describing: (bytes))])
        appendDiagnosticLog(.test(kind: assembly.capability == .compact ? .navigationCompact : .navigationFull,
                                  state: .succeeded,
                                  packets: assembly.fields.count,
                                  bytes: bytes))
    }

    private func runLocalNavigationFixture() {
        guard let assembly = assembleLocalNavigation() else { return }
        let state: NiuBLEDiagnosticLog.TestState
        let label: String
        switch navigationFixtureControl.selectedSegmentIndex {
        case 1: state = .failed; label = CWL("失败")
        case 2: state = .failed; label = CWL("超时")
        default: state = .succeeded; label = CWL("成功")
        }
        let bytes = assembly.fields.reduce(0) { $0 + $1.key.utf8.count + $1.value.utf8.count }
        navigationTestStatusLabel.text = CWL("本地结果演练：{1}（本机模拟，不代表车辆） · {2} · {3} 字段 · {4} 字节",
                                             [label, assembly.family.title,
                                              String(assembly.fields.count), String(bytes)])
        appendDiagnosticLog(.test(kind: assembly.capability == .compact ? .navigationCompact : .navigationFull,
                                  state: state,
                                  packets: assembly.fields.count,
                                  bytes: bytes))
    }

    private func confirmNavigationSend() {
        guard let step = currentNavigationStep() else {
            navigationTestStatusLabel.text = CWL("请输入有效的转向码、剩余米数和扩展字段。")
            return
        }
        guard let provider = navigationProvider,
              let fieldSource = provider as? NiuBLEAuthorizedNavigationFieldSource else {
            navigationTestStatusLabel.text = CWL("未接入已授权车辆适配器：不会发送导航字段。上面的本地组装与演练仍可用。")
            appendDiagnosticLog(.test(kind: .navigationCompact, state: .unavailable, packets: 0, bytes: 0))
            return
        }
        guard !isDisposed, notificationPhase == .listening, isNavigationProviderLive(provider) else {
            navigationTestStatusLabel.text = CWL("已授权适配器未就绪或会话已断开：不会发送。")
            return
        }
        let assembly: NiuNavigationAssembly
        do {
            assembly = try NiuNavigationAssembler.assemble(step: step,
                                                           family: fieldSource.navigationFamily,
                                                           capability: fieldSource.navigationCapability)
        } catch {
            navigationTestStatusLabel.text = CWL("会话能力下的组装失败：{1}", [String(describing: error)])
            return
        }
        let bytes = assembly.fields.reduce(0) { $0 + $1.key.utf8.count + $1.value.utf8.count }
        let alert = UIAlertController(
            title: CWL("确认安全停车"),
            message: CWL("将通过已授权适配器发送一次导航字段（{1} · {2} · {3} 字段 / {4} 字节）。仅发送一次。", [String(describing: (assembly.family.title)), String(describing: (assembly.capability.title)), String(describing: (assembly.fields.count)), String(describing: (bytes))]),
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
        alert.addAction(UIAlertAction(title: CWL("我已安全停车，发送一次"), style: .destructive) { [weak self] _ in
            guard let self, self.navigationProvider === provider,
                  self.isNavigationProviderLive(provider) else {
                self?.navigationTestStatusLabel.text = CWL("发送前会话已变化，已取消。")
                return
            }
            do {
                try fieldSource.submitNavigationFields(assembly.fields)
                self.navigationTestStatusLabel.text = CWL("已提交一次导航字段（{1} · {2} 字段）；等待适配器自身的确认，本页不解析原始回包。",
                                                          [assembly.family.title,
                                                           String(assembly.fields.count)])
                self.appendDiagnosticLog(.test(kind: assembly.capability == .compact ? .navigationCompact : .navigationFull,
                                               state: .started,
                                               packets: assembly.fields.count,
                                               bytes: bytes))
            } catch {
                self.navigationTestStatusLabel.text = CWL("发送失败：{1}", [String(describing: error)])
                self.appendDiagnosticLog(.test(kind: assembly.capability == .compact ? .navigationCompact : .navigationFull,
                                               state: .failed,
                                               packets: assembly.fields.count,
                                               bytes: bytes))
            }
        })
        present(alert, animated: true)
    }

    // MARK: - BLE diagnostic log

    private func appendDiagnosticLog(_ event: NiuBLEDiagnosticLog.Event, at date: Date = Date()) {
        Self.recordDiagnosticEvent(event, at: date)
    }

    @objc private func diagnosticLogDidChange() {
        scheduleDiagnosticLogRefresh()
    }

    private func scheduleDiagnosticLogRefresh() {
        guard isViewLoaded, viewIfLoaded?.window != nil,
              presentationMode == .diagnostics, logRefreshWorkItem == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.logRefreshWorkItem = nil
            self.refreshDiagnosticLogUI()
        }
        logRefreshWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    private func refreshDiagnosticLogUI() {
        guard isViewLoaded else { return }
        logTextView.text = Self.diagnosticLogText(preview: true)
    }

    private static func diagnosticLogText(preview: Bool = false) -> String {
        let elapsed = Int(diagnosticLog.elapsed(at: Date()))
        var lines: [String] = [
            CWL("CarWithin 蓝牙诊断日志（本机内存，手动导出）"),
            "Git " + (Bundle.main.object(forInfoDictionaryKey: "CarWithinGitCommit") as? String ?? "local"),
            CWL("共 {1} 条 · 丢弃 {2} 条 · 已记录 {3} 秒", [String(describing: (diagnosticLog.entryCount)), String(describing: (diagnosticLog.droppedCount)), String(describing: (elapsed))]),
            CWL("累计 RX {1} 包 / {2} 字节 · TX {3} 次 / {4} 字节（失败 {5}）· 已确认业务 ACK {6} 组", [String(describing: (diagnosticLog.rxPackets)), String(describing: (diagnosticLog.rxBytes)), String(describing: (diagnosticLog.txWrites)), String(describing: (diagnosticLog.txBytes)), String(describing: (diagnosticLog.txFailures)), String(describing: (diagnosticLog.acknowledgedGroups))]),
            CWL("帧级记录仅含截断 hex（≤32 字节），不含凭据、设备标识、名称或地址；未接入已授权适配器时不会产生 TX 或业务 ACK。"),
            ""
        ]
        lines.insert(contentsOf: DiagnosticDeviceInfo.lines, at: 2)
        let entries = diagnosticLog.entries.suffix(preview ? 256 : diagnosticLog.entryCount)
        if preview && diagnosticLog.entryCount > 256 { lines.append(CWL("仅预览最近 256 条，导出包含全部保留记录。")) }
        if entries.isEmpty {
            lines.append(CWL("暂无日志。"))
        } else {
            for entry in entries {
                lines.append("\(logTimeFormatter.string(from: entry.timestamp))  \(diagnosticLogLine(entry))")
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func diagnosticLogLine(_ entry: NiuBLEDiagnosticLog.Entry) -> String {
        switch entry.event {
        case .connected(let services):
            return CWL("连接 · GATT 服务 {1} 个", [String(describing: (services))])
        case .serviceMatched(let version, let notifyRole, let transmitRole, let acknowledgedWrite):
            return CWL("小牛服务 · 协议版本 {1} · 通知特征 {2} · TX 特征 {3} · 有响应写入 {4}", [String(describing: (version)), String(describing: (flagText(notifyRole))), String(describing: (flagText(transmitRole))), String(describing: (flagText(acknowledgedWrite)))])
        case .limits(let withResponse, let withoutResponse):
            return CWL("写入上限 · 有响应 {1} 字节 · 无响应 {2} 字节", [String(describing: (withResponse)), String(describing: (withoutResponse))])
        case .disconnected(let code):
            return CWL("断开 · 原因码 {1}", [String(describing: (code))])
        case .notificationRequest(let enable):
            let action = enable ? CWL("订阅") : CWL("取消订阅")
            return CWL("通知请求 · {1}", [String(describing: (action))])
        case .notificationConfirmed(let enable, let elapsed):
            let action = enable ? CWL("订阅") : CWL("取消订阅")
            return CWL("通知已确认 · {1} · {2} 毫秒", [String(describing: (action)), String(describing: (elapsed))])
        case .notificationFailed(let enable, let elapsed, let errorCode):
            let action = enable ? CWL("订阅") : CWL("取消订阅")
            return CWL("通知失败 · {1} · {2} 毫秒 · 错误码 {3}", [String(describing: (action)), String(describing: (elapsed)), String(describing: (errorCode))])
        case .notificationTimedOut(let enable, let elapsed):
            let action = enable ? CWL("订阅") : CWL("取消订阅")
            return CWL("通知超时 · {1} · {2} 毫秒", [String(describing: (action)), String(describing: (elapsed))])
        case .notifications(let count, let bytes):
            return CWL("RX 通知 · +{1} 包 · +{2} 字节", [String(describing: (count)), String(describing: (bytes))])
        case .transmitStart(let bytes):
            return CWL("TX 写入开始 · {1} 字节 · 有响应", [String(describing: (bytes))])
        case .transmitComplete(let bytes, let elapsed):
            return CWL("TX 写入完成 · {1} 字节 · {2} 毫秒", [String(describing: (bytes)), String(describing: (elapsed))])
        case .transmitFailure(let bytes, let errorCode):
            return CWL("TX 写入失败 · {1} 字节 · 错误码 {2}", [String(describing: (bytes)), String(describing: (errorCode))])
        case .acknowledgement(let group, let missing):
            return CWL("业务 ACK 已确认 · 分片组 {1} · 缺失 {2}", [String(describing: (group)), String(describing: (missing))])
        case .frame(let direction, let bytes, let hex):
            let label = direction == .tx ? "TX" : "RX"
            return CWL("{1} 帧 · {2} 字节 · {3}", [String(describing: (label)), String(describing: (bytes)), String(describing: (hex))])
        case .test(let kind, let state, let packets, let bytes):
            let name: String
            switch kind {
            case .sampleWrite: name = CWL("仪表写入测试")
            case .notificationConfiguration: name = CWL("仪表通知配置测试")
            case .navigationCompact: name = CWL("导航测试 · 精简转向（本地/已授权）")
            case .navigationFull: name = CWL("导航测试 · 完整转向（本地/已授权）")
            case .navigationImage: name = CWL("导航测试 · 图片导航（本地/已授权）")
            }
            let stateText: String
            switch state {
            case .started: stateText = CWL("开始")
            case .succeeded: stateText = CWL("成功")
            case .failed: stateText = CWL("失败")
            case .cancelled: stateText = CWL("取消")
            case .unavailable: stateText = CWL("不可用")
            }
            return CWL("{1} · {2} · 分片/包 {3} · 字节 {4}", [String(describing: (name)), String(describing: (stateText)), String(describing: (packets)), String(describing: (bytes))])
        case .vehicleAuthorization(let offline, let state, let attempt, let reason):
            let prefix = offline ? CWL("离线车辆认证") : CWL("车辆认证（已授权适配器）")
            return CWL("{1} · {2} · 尝试 {3} · {4}", [String(describing: (prefix)), String(describing: (vehicleAuthorizationStateText(state))), String(describing: (attempt)), String(describing: (vehicleAuthorizationReasonText(reason)))])
        case .photoStage(let text): return text
        case .kqiAuthorization(let diagnostic): return diagnostic.localizedText()
        case .wheelPairing(let event): return event.localizedText()
        case .navigationStream(let summary):
            let channel = summary.local ? CWL("本地回环") : CWL("真实通道")
            let phase: String
            switch summary.phase {
            case .started: phase = CWL("开始")
            case .stopped: phase = CWL("停止")
            case .failed: phase = CWL("失败")
            case .timedOut: phase = CWL("超时")
            case .syncConfirmed: phase = CWL("速率同步确认")
            }
            return CWL("连续导航图片 · {1} · {2} · 完成帧 {3} · 失败码 {4}", [String(describing: (channel)), String(describing: (phase)), String(describing: (summary.completedFrames)), String(describing: (summary.failureCode))])
        }
    }

    private static func flagText(_ value: Bool) -> String {
        value ? CWL("是") : CWL("否")
    }

    private func copyDiagnosticLog() {
        Self.diagnosticLog.flush(at: Date())
        UIPasteboard.general.string = Self.diagnosticLogText()
        logStatusLabel.text = CWL("已复制到剪贴板（仅本机内存内容，不含设备标识或原始字节）。")
    }

    private func clearDiagnosticLog() {
        Self.clearSessionLog()
        refreshDiagnosticLogUI()
        logStatusLabel.text = CWL("本次蓝牙明细已清空。连接与通知不受影响，新的记录会继续追加。")
    }

    private func exportDiagnosticLog() {
        Self.diagnosticLog.flush(at: Date())
        guard let data = Self.diagnosticLogText().data(using: .utf8) else { return }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("CarWithin-BLE-log-\(UUID().uuidString).txt")
        do {
            try data.write(to: url, options: [.atomic])
        } catch {
            logStatusLabel.text = CWL("导出失败：无法生成临时日志文件（错误码 {1}）。", [String(describing: ((error as NSError).code))])
            return
        }
        let activity = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        activity.completionWithItemsHandler = { _, _, _, _ in
            try? FileManager.default.removeItem(at: url)
        }
        if let popover = activity.popoverPresentationController {
            popover.sourceView = exportLogButton
            popover.sourceRect = exportLogButton.bounds
            popover.permittedArrowDirections = .any
        }
        present(activity, animated: true) { [weak self] in
            self?.logStatusLabel.text = CWL("已生成一次性临时日志文件，分享完成或取消后立即删除；不会自动上传。")
        }
    }

    // MARK: - Internal authorized navigation injection

    // No default provider exists. The app UI never calls these entry points; they
    // accept only typed semantic messages from an explicitly injected provider.

    func attachAuthorizedNavigationProvider(_ provider: NiuBLEAuthorizedNavigationProvider?) {
        precondition(Thread.isMainThread)
        navigationProvider = provider
        rebuildNavigationTransport()
        refreshAuthorizedSessionBinding()
        updateWheelStatus()
        updateImageTransferControls()
    }

    func refreshAuthorizedNavigationBinding() {
        precondition(Thread.isMainThread)
        rebuildNavigationTransport()
    }

    func sendAuthorizedNavigationMessage(_ message: NiuBLEProjectionMessage) throws {
        precondition(Thread.isMainThread)
        guard let provider = navigationProvider else {
            throw NiuBLEAuthorizedNavigationError.noProvider
        }
        guard notificationPhase == .listening else {
            throw NiuBLEAuthorizedNavigationError.notListening
        }
        if navigationTransport == nil {
            rebuildNavigationTransport()
        }
        guard let transport = navigationTransport,
              navigationChannel?.epoch == connectionEpoch else {
            throw NiuBLEAuthorizedNavigationError.notReady
        }
        guard isNavigationProviderLive(provider) else {
            invalidateNavigationTransport()
            throw NiuBLEAuthorizedNavigationError.notAuthorized
        }
        switch transport.state {
        case .closed:
            throw NiuBLEAuthorizedNavigationError.transportClosed
        case .failed(let error):
            throw error
        case .idle, .writing:
            break
        }
        try transport.send(message)
    }

    private func isNavigationProviderLive(_ provider: NiuBLEAuthorizedNavigationProvider) -> Bool {
        let expectedProviderEpoch = navigationProviderEpoch ?? provider.connectionEpoch
        guard !isDisposed,
              notificationPhase == .listening,
              let peripheral = connectedPeripheral,
              peripheral.state == .connected,
              let match = niuMatch,
              let roles = roleResolution.roles,
              let notify = notifyCharacteristic,
              let transmit = transmitCharacteristic,
              navigationProvider === provider,
              roles.isAcknowledgedWriteAvailable,
              notify.properties.contains(.notify),
              transmit.properties.contains(.write),
              notify.service?.uuid.uuidString.lowercased() == match.serviceUUID.lowercased(),
              transmit.service?.uuid.uuidString.lowercased() == match.serviceUUID.lowercased(),
              notify.uuid.uuidString.lowercased() == roles.notifyUUID.lowercased(),
              transmit.uuid.uuidString.lowercased() == roles.transmitUUID.lowercased(),
              NiuBLENavigationBindingValidator.isReady(
                  providerReady: provider.isReady,
                  providerPeer: provider.peerUUID,
                  providerEpoch: provider.connectionEpoch,
                  providerProtocolVersion: provider.protocolVersion,
                  providerMTU: provider.mtu,
                  expectedPeer: peripheral.identifier,
                  expectedEpoch: expectedProviderEpoch,
                  expectedProtocolVersion: match.protocolVersion,
                  maximumWriteLength: peripheral.maximumWriteValueLength(for: .withResponse)
              ) else {
            return false
        }
        return true
    }

    private func isNavigationBindingLive(peripheral: CBPeripheral,
                                         characteristic: CBCharacteristic,
                                         provider: NiuBLEAuthorizedNavigationProvider,
                                         epoch: Int) -> Bool {
        guard connectedPeripheral === peripheral,
              connectionEpoch == epoch,
              transmitCharacteristic === characteristic,
              isNavigationProviderLive(provider) else {
            return false
        }
        return true
    }

    private func rebuildNavigationTransport() {
        precondition(Thread.isMainThread)
        invalidateNavigationTransport()
        guard let provider = navigationProvider,
              let peripheral = connectedPeripheral,
              let characteristic = transmitCharacteristic,
              let roles = roleResolution.roles,
              notificationPhase == .listening,
              roles.isAcknowledgedWriteAvailable,
              characteristic.properties.contains(.write),
              isNavigationProviderLive(provider) else {
            return
        }
        let epoch = connectionEpoch
        let generation = UInt32(truncatingIfNeeded: epoch)
        navigationProviderEpoch = provider.connectionEpoch
        (provider as? NiuBLEAuthorizedNavigationModuleProvider)?.onPhotoEvent = { [weak self] text in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.connectionEpoch == epoch else { return }
                self.appendDiagnosticLog(.photoStage(text))
            }
        }
        let channel = NiuBLECoreBluetoothNavigationChannel(
            peripheral: peripheral,
            characteristic: characteristic,
            provider: provider,
            epoch: epoch,
            generation: generation,
            validation: { [weak self] in
                self?.isNavigationBindingLive(peripheral: peripheral,
                                              characteristic: characteristic,
                                              provider: provider,
                                              epoch: epoch) ?? false
            }
        )
        (provider as? NiuBLEAuthorizedNavigationModuleProvider)?.bindPhotoPreparation { [weak channel] frame, done in
            guard let channel else { done(false); return }
            channel.writeNavigationFrame(frame) { result in
                switch result {
                case .success: done(true)
                case .failure: done(false)
                }
            }
        }
        (provider as? NiuBLEAuthorizedNavigationModuleProvider)?.bindPhotoPreparationCancellation { [weak channel] in
            channel?.cancelPendingNavigationWrite()
        }
        let transport = NiuBLEProjectionNavigationTransport(channel: channel, timeout: 5)
        transport.setNotificationObserver { [weak self, weak provider] data in
            guard let self, let provider else { return }
            self.deliverEphemeralNavigationNotification(data, to: provider, epoch: epoch)
        }
        channel.onWriteStarted = { [weak self] bytes in
            self?.appendDiagnosticLog(.transmitStart(bytes: bytes))
        }
        channel.onWriteFinished = { [weak self] bytes, elapsed, errorCode in
            guard let self else { return }
            if let errorCode {
                self.appendDiagnosticLog(.transmitFailure(bytes: bytes, errorCode: errorCode))
            } else {
                self.appendDiagnosticLog(.transmitComplete(bytes: bytes,
                                                          elapsedMilliseconds: elapsed))
            }
        }
        navigationGeneration = generation
        navigationChannel = channel
        navigationTransport = transport
    }

    private func deliverEphemeralNavigationNotification(_ data: Data,
                                                       to provider: NiuBLEAuthorizedNavigationProvider,
                                                       epoch: Int) {
        precondition(Thread.isMainThread)
        guard !isDisposed,
              connectionEpoch == epoch,
              navigationProvider === provider,
              isNavigationProviderLive(provider) else { return }
        if authorizedIntegration.receiveCompatibilityNotification(data) { return }
        provider.receiveNavigationNotification(data)
        guard isNavigationProviderLive(provider) else {
            invalidateRejectedLiveNavigationProvider(provider)
            return
        }
        handleSampleWriteNotification(data, from: provider)
        handleIntegrationNotification(data, from: provider)
    }

    /// A module-invalidated live provider stops any active transfer and is
    /// detached without touching an independently injected foreign provider.
    private func invalidateRejectedLiveNavigationProvider(
        _ provider: NiuBLEAuthorizedNavigationProvider
    ) {
        guard let source = liveAttachedNavigationSource,
              (source as AnyObject) === (provider as AnyObject),
              let current = navigationProvider,
              (current as AnyObject) === (provider as AnyObject) else { return }
        if authorizedIntegration.isTransferActive {
            stopImageTransfer()
        }
        if sampleWriteSender != nil {
            cancelSampleWriteTest(detail: CWL("导航控制回复无效，已停止后续写入。"))
        }
        if let handoffProvider = kqiNavigationHandoff.provider,
           (handoffProvider as AnyObject) === (provider as AnyObject) {
            kqiNavigationHandoff.invalidate()
        }
        attachAuthorizedNavigationProvider(nil)
        liveAttachedNavigationSource = nil
        liveNavigationAttachSkipped = false
    }

    /// Only a verified, session-bound ACK supplied by an opt-in provider may reach
    /// the sender. Raw notifications are never interpreted here.
    private func handleSampleWriteNotification(_ data: Data,
                                               from provider: NiuBLEAuthorizedNavigationProvider) {
        guard let sender = sampleWriteSender,
              let transport = navigationTransport,
              let ackSource = provider as? NiuBLEAuthorizedNavigationAckSource else {
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        if let retransmitSource = provider as? NiuBLEAuthorizedNavigationRetransmitAckSource,
           let chunkAcknowledgement = retransmitSource.parseNavigationRetransmitAcknowledgement(
                data, sessionToken: transport.sessionToken) {
            guard NiuBLEProjectionAckGate.accepts(
                chunkAcknowledgement,
                sessionToken: transport.sessionToken,
                chunkCount: sender.lastTransferDescriptor?.chunkCount ?? 0) else {
                return
            }
            do {
                try sender.receiveChunkAcknowledgement(chunkAcknowledgement, now: now)
            } catch {
                // The sender already fails closed; the outcome is published below.
            }
            if sender.isActive {
                publishSampleWriteProgress(sender)
            } else {
                publishSampleWriteOutcome(sender)
            }
            return
        }
        guard let acknowledgement = ackSource.parseNavigationAcknowledgement(
                data,
                sessionToken: transport.sessionToken),
              NiuBLEProjectionAckGate.accepts(acknowledgement,
                                              sessionToken: transport.sessionToken,
                                              chunkCount: sender.lastTransferDescriptor?.chunkCount ?? 0) else {
            return
        }
        do {
            try sender.receive(acknowledgement, now: now)
            appendDiagnosticLog(.acknowledgement(group: Int(acknowledgement.confirmedThroughIndex),
                                                 missing: acknowledgement.missingIndices.count))
        } catch {
            // The sender already fails closed; the outcome is published below.
        }
        if sender.isActive {
            publishSampleWriteProgress(sender)
        } else {
            publishSampleWriteOutcome(sender)
        }
    }

    private func invalidateNavigationTransport() {
        precondition(Thread.isMainThread)
        authorizedIntegration.endCompatibilitySession(reason: CWL("蓝牙连接或导航通道已变化"))
        navigationTransport?.invalidate()
        navigationChannel?.invalidate()
        navigationTransport = nil
        navigationChannel = nil
        navigationProviderEpoch = nil
        navigationGeneration = 0
    }

    private func previewProtocolResolution() -> NiuProtocolVersionResolution {
        let resolved = settings.resolveProtocolVersion(detectedVersion: inferredProtocolVersion,
                                                       connectedDeviceHash: connectedDeviceHash,
                                                       localProfile: localProfile)
        // Manual, live GATT and saved local-profile values always win. Only the
        // unknown-protocol fallback follows the active BLE vehicle preference;
        // this preview never changes the protocol used on wire.
        guard resolved.source == .example else { return resolved }
        let model = NiuPhotoModel.current
        let observed = NiuBLEPreset.selected.flatMap {
            NiuBLEPresetMetadata.lastProtocol(for: $0.digest)
        }
        let version = NiuBLECustomPresetStore.active(for: model)?.protocolVersion
            ?? model.defaultBLEProtocolVersion(observed: observed)
        return NiuProtocolVersionResolution(
            version: version,
            source: .example,
            label: CWL("自动（车型默认 {1}）", [String(describing: (version))]))
    }

    private func setConnectedDeviceHash(_ hash: String?) {
        let changed = connectedDeviceHash != hash
        connectedDeviceHash = hash
        updateLocalDashboardUI()
        if changed {
            buildOfflinePreview()
        }
    }

    private func updateLocalDashboardUI() {
        let all = NiuLocalCapability.allCases
        let crossDevice = localProfile != nil
            && connectedDeviceHash != nil
            && connectedDeviceHash != localProfile?.deviceHash
        if crossDevice {
            pendingLocalCapability = .unknown
            localCapabilityControl.selectedSegmentIndex = 0
            localCapabilityControl.isEnabled = false
        } else if let profile = localProfile {
            pendingLocalCapability = profile.capability
            localCapabilityControl.selectedSegmentIndex = all.firstIndex(of: profile.capability) ?? 0
            localCapabilityControl.isEnabled = true
        } else {
            let index = max(0, min(localCapabilityControl.selectedSegmentIndex, all.count - 1))
            pendingLocalCapability = all[index]
            localCapabilityControl.isEnabled = true
        }
        localDashboardGuidanceLabel.text = pendingLocalCapability.guidance

        let canRemember = connectedPeripheral != nil
            && connectedDeviceHash != nil
            && niuMatch != nil
            && characteristicPairStatus == .complete
        rememberDashboardButton.isEnabled = canRemember
        forgetDashboardButton.isEnabled = localProfile != nil

        if let profile = localProfile {
            if connectedDeviceHash == profile.deviceHash {
                rememberDashboardButton.setTitle(CWL("更新本地仪表"), for: .normal)
            } else {
                rememberDashboardButton.setTitle(CWL("替换本地仪表"), for: .normal)
            }
            var text = CWL("本地仪表：{1} · 协议 {2} · {3}\n", [String(describing: (profile.maskedDigest)), String(describing: (profile.protocolVersion)), String(describing: (profile.capability.title))])
            if let connectedDeviceHash {
                if connectedDeviceHash == profile.deviceHash {
                    text += CWL("当前设备摘要匹配；仅 GATT 记录，每次连接仍需重新验证服务与配套特征，业务会话仍需已授权适配器。")
                    if let match = niuMatch {
                        if match.protocolVersion != profile.protocolVersion {
                            text += CWL("\n本地档案协议 {1} 与本次 {2} 不一致，请重新记住或忘记。", [String(describing: (profile.protocolVersion)), String(describing: (match.protocolVersion))])
                        }
                        if characteristicPairStatus == .missing {
                            text += CWL("\n本次缺少配套特征，本地档案可能已过期；请重新记住或忘记。")
                        }
                    } else if controllerPhase == .serviceDetected {
                        text += CWL("\n本次未识别到已保存的小牛服务，请重新扫描/验证。")
                    } else if connectedPeripheral != nil {
                        text += CWL("\n等待本次服务验证；本地档案不会替代授权或业务会话。")
                    }
                } else {
                    text += CWL("当前连接不是此本地仪表；不会复用其版本或能力。")
                }
            } else {
                text += CWL("仅本地档案，可离线用于扫描匹配与预览；不是车辆授权或业务会话。")
            }
            localDashboardStatusLabel.text = text
        } else {
            rememberDashboardButton.setTitle(CWL("记住当前仪表"), for: .normal)
            if canRemember {
                localDashboardStatusLabel.text = CWL("识别到完整小牛服务；点按“记住当前仪表”保存本地摘要、协议和能力。仅 GATT，不代表车辆授权。")
            } else {
                localDashboardStatusLabel.text = CWL("未记住。连接并确认小牛服务与配套特征后可记住；仅 GATT，不代表车辆授权。")
            }
        }
    }

    private func localCapabilityChanged() {
        guard localProfile == nil || localProfile?.canEditCapability(connectedDeviceHash: connectedDeviceHash) == true else {
            updateLocalDashboardUI()
            return
        }
        let all = NiuLocalCapability.allCases
        let index = max(0, min(localCapabilityControl.selectedSegmentIndex, all.count - 1))
        pendingLocalCapability = all[index]
        if var profile = localProfile {
            profile.capability = pendingLocalCapability
            profile.save()
            localProfile = profile
        }
        updateLocalDashboardUI()
    }

    private func rememberLocalDashboard() {
        guard let peripheral = connectedPeripheral,
              let match = niuMatch,
              connectedDeviceHash != nil,
              characteristicPairStatus == .complete,
              let profile = NiuLocalDashboardProfile.make(
                  identifier: peripheral.identifier.uuidString,
                  protocolVersion: match.protocolVersion,
                  capability: pendingLocalCapability
              ) else {
            updateLocalDashboardUI()
            return
        }
        profile.save()
        localProfile = profile
        updateLocalDashboardUI()
        rebuildDevices()
        buildOfflinePreview()
    }

    private func forgetLocalDashboard() {
        NiuLocalDashboardProfile.clear()
        localProfile = nil
        pendingLocalCapability = .unknown
        localCapabilityControl.selectedSegmentIndex = 0
        updateLocalDashboardUI()
        rebuildDevices()
        buildOfflinePreview()
    }

    private func connect(_ peripheral: CBPeripheral) {
        guard connectedPeripheral == nil, connectingPeripheral == nil else { return }
        resetFXProDiscoveryState()
        stopScan()
        if presentationMode == .projectionExperiment || presentationMode == .singleImageTest { clear(devicesStack) }
        recordConnection("蓝牙投屏：正在连接仪表")
        connectionEpoch += 1
        let epoch = connectionEpoch
        let timeout = TimeInterval(settings.connectTimeoutSeconds)
        controllerPhase = .connecting
        setConnectedDeviceHash(NiuLocalDashboardProfile.hashIdentifier(peripheral.identifier.uuidString))
        clearNIUDetection()
        updateLocalDashboardUI()
        connectingPeripheral = peripheral
        peripheral.delegate = self
        disconnectButton.isHidden = false
        scanButton.isEnabled = false
        updateWheelCaptureLiveStatus()
        setStatus(CWL("正在连接 {1}…（{2} 秒超时）", [String(describing: (displayName(peripheral))), String(describing: (Int(timeout)))]))
        central?.connect(peripheral, options: nil)

        connectWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self, weak peripheral] in
            guard let self, let peripheral,
                  !self.isDisposed, self.connectionEpoch == epoch,
                  self.connectingPeripheral === peripheral else { return }
            if self.isPhoneHotspotRecoveryConnection(peripheral) {
                self.failPhoneHotspotRecoveryAttempt(reason: CWL("连接超时"))
                return
            }
            if self.presentationMode == .networkProvisioning, let gate = self.provisioningGate, gate.isActive {
                gate.fail(CWL("连接已选择的蓝牙仪表超时，未继续授权或发送密码。"), reason: .notConnected)
                self.reportProvisioningState(gate.state)
            }
            self.setStatus(CWL("连接超时，已取消并清理连接。"))
            self.central?.cancelPeripheralConnection(peripheral)
            self.finishConnectionState(reason: 1)
        }
        connectWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: work)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard !isDisposed, connectingPeripheral === peripheral else {
            central.cancelPeripheralConnection(peripheral)
            return
        }
        connectWorkItem?.cancel()
        connectWorkItem = nil
        connectingPeripheral = nil
        connectedPeripheral = peripheral
        updateWheelCaptureLiveStatus()
        if presentationMode == .networkProvisioning {
            let digest = NiuLocalDashboardProfile.hashIdentifier(peripheral.identifier.uuidString)
            let label = provisioningCredentialLabel(for: peripheral.identifier)
            let recovering = isPhoneHotspotRecoveryConnection(peripheral)
            if recovering {
                guard phoneHotspotRecoveryContextMatches(),
                      let binding = phoneHotspotRecoveryBinding,
                      digest == binding.digest else {
                    stopPhoneHotspotPollingRecovery(
                        message: CWL("蓝牙重连期间车辆、车型、预设或会话已变化，已停止自动重连。"),
                        reason: .sessionChanged)
                    return
                }
            }
            guard let gate = provisioningGate,
                  gate.connected(peerDigest: digest, credentialLabel: label,
                                 selectedPresetDigest: NiuBLEPreset.selected?.digest,
                                 environmentCurrent: provisioningEnvironmentIsCurrent()) else {
                let state = provisioningGate?.state ?? .failed(CWL("没有有效的配网授权会话。"))
                if recovering {
                    stopPhoneHotspotPollingRecovery(
                        message: CWL("蓝牙重连后的设备、账户车辆或配网环境校验未通过，已停止自动重连。"),
                        reason: .vehicleMismatch)
                } else {
                    central.cancelPeripheralConnection(peripheral)
                    connectedPeripheral = nil
                    peripheral.delegate = nil
                    finishConnectionState(reason: 2)
                    reportProvisioningState(state)
                }
                return
            }
            if let state = provisioningGate?.state { reportProvisioningState(state) }
        }
        peripheral.delegate = self
        resetNotificationState(disable: false)
        resetFXProDiscoveryState()
        roleResolution = .notChecked
        notifyCharacteristic = nil
        transmitCharacteristic = nil
        controllerPhase = .systemConnected
        setConnectedDeviceHash(NiuLocalDashboardProfile.hashIdentifier(peripheral.identifier.uuidString))
        servicesStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        characteristicsStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        servicesStack.addArrangedSubview(makePlaceholder(CWL("正在发现 GATT 服务…")))
        characteristicsStack.addArrangedSubview(makePlaceholder(CWL("点选服务后显示特征 UUID 与属性。")))
        selectedService = nil
        characteristics.removeAll()
        let timeout = TimeInterval(settings.discoveryTimeoutSeconds)
        setStatus(CWL("已连接 {1}，正在发现 GATT 服务…（{2} 秒超时）", [String(describing: (displayName(peripheral))), String(describing: (Int(timeout)))]))
        updateRadioDetails(for: peripheral)
        appendDiagnosticLog(.connected(serviceCount: peripheral.services?.count ?? 0))
        peripheral.discoverServices(nil)
        scheduleDiscoveryTimeout(for: peripheral)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard !isDisposed, connectingPeripheral === peripheral else { return }
        connectWorkItem?.cancel()
        connectWorkItem = nil
        appendDiagnosticLog(.photoStage("蓝牙连接失败"))
        let detail = error?.localizedDescription ?? CWL("未知错误")
        if isPhoneHotspotRecoveryConnection(peripheral) {
            failPhoneHotspotRecoveryAttempt(reason: CWL("蓝牙连接失败"))
            return
        }
        if presentationMode == .networkProvisioning, let gate = provisioningGate, gate.isActive {
            gate.fail(CWL("连接已选择的蓝牙仪表失败，未继续授权或发送密码。"), reason: .notConnected)
            reportProvisioningState(gate.state)
        }
        let reconnecting = liveReconnectActive
        finishConnectionState(reason: 2)
        controllerPhase = .error
        setStatus(reconnecting ? CWL("自动重连连接失败，等待有限重试…") : CWL("连接失败：{1}", [String(describing: (detail))]))
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard !isDisposed,
              connectedPeripheral === peripheral || connectingPeripheral === peripheral else { return }
        if dashboardRepair && provisioningGate?.continuationConsumed != true {
            finishDashboardRepair(CWL("蓝牙已断开，未发送重启请求。请重新进入修复页面。"))
            return
        }
        if phoneHotspotRecoveryCleanupInProgress { return }
        let detail = error?.localizedDescription
        if connectedPeripheral === peripheral,
           beginPhoneHotspotPollingRecoveryIfNeeded(peripheral: peripheral, error: error) {
            return
        }
        if phoneHotspotRecovery.isRecovering, phoneHotspotRecoveryBinding?.peer == peripheral.identifier {
            failPhoneHotspotRecoveryAttempt(reason: detail ?? CWL("蓝牙连接再次断开"))
            return
        }
        if presentationMode == .networkProvisioning, let gate = provisioningGate, gate.isActive,
           !provisioningAuthorizedNotified {
            gate.fail(CWL("蓝牙连接已断开，未发送配网信息，也不会自动重试。"), reason: .notConnected)
            reportProvisioningState(gate.state)
        }
        let wasLiveContinuous = livePhotoID != nil && !singleFrame
        if liveReconnectActive && liveReconnectBoundPeer == peripheral.identifier {
            finishConnectionState(reason: detail == nil ? 0 : 2)
            setStatus(CWL("自动重连链路再次断开，准备有限重试…"))
            return
        }
        if wasLiveContinuous && NiuPhotoField.autoReconnect && startLiveReconnectAfterUnexpectedLoss() {
            return
        }
        finishConnectionState(reason: detail == nil ? 0 : 2)
        if livePhotoID != nil || imagePreparationID != nil {
            endLivePhotos(CWL("蓝牙意外断开，已停止图片发送，请重新连接后重试。"))
        }
        if let detail {
            setStatus(CWL("连接已断开：{1}", [String(describing: (detail))]))
        } else {
            setStatus(CWL("连接已断开，可重新扫描。"))
        }
    }

    private func fxProBlockReason(for failure: NiuFXProDiscoveryFailure) -> NiuProvisioningBlockReason {
        switch failure {
        case .credentialUnavailable:
            return .notAuthorized
        case .credentialProtocolUnsupported, .protocolMismatch:
            return .protocolMismatch
        default:
            return .serviceRoleUnavailable
        }
    }

    private func failFXProvisioning(_ message: String,
                                    reason: NiuProvisioningBlockReason,
                                    detail: String,
                                    peripheral: CBPeripheral) {
        fxProDiscoveryActive = false
        characteristicWorkItem?.cancel()
        characteristicWorkItem = nil
        appendDiagnosticLog(.photoStage("手机热点兼容：\(detail)（\(reason.logLabel)）"))
        if let gate = provisioningGate, gate.isActive {
            gate.fail(message, reason: reason)
            reportProvisioningState(gate.state)
        }
        central?.cancelPeripheralConnection(peripheral)
        finishConnectionState(reason: 2)
    }

    private func finishFXAllServiceDiscovery(peripheral: CBPeripheral) {
        guard isPhoneHotspotCompatibilityProvisioning,
              connectedPeripheral === peripheral,
              let services = peripheral.services else { return }
        guard phoneHotspotDiscoveryStillCurrent() else {
            failFXProvisioning(CWL("发现期间车型、预设或连接方式已变化，未继续授权或提交配网。"),
                               reason: .sessionChanged,
                               detail: CWL("手机热点兼容发现上下文已变化"),
                               peripheral: peripheral)
            return
        }
        var descriptors: [NiuFXProCharacteristicDescriptor] = []
        var characteristicMap: [String: [String: CBCharacteristic]] = [:]
        for service in services {
            guard let serviceCharacteristics = fxProDiscoveredByService[ObjectIdentifier(service)] else { continue }
            let serviceUUID = service.uuid.uuidString.lowercased()
            for characteristic in serviceCharacteristics {
                let uuid = characteristic.uuid.uuidString.lowercased()
                descriptors.append(NiuFXProCharacteristicDescriptor(
                    serviceUUID: serviceUUID, uuid: uuid,
                    properties: pureProperties(characteristic.properties)))
                characteristicMap[serviceUUID, default: [:]][uuid] = characteristic
            }
        }
        guard let credentials = NiuKqiCredentialVault.shared.current(for: peripheral.identifier) else {
            failFXProvisioning(CWL("当前账户没有可用于该仪表的车辆凭据，未继续票据读取或授权。"),
                               reason: .notAuthorized,
                               detail: CWL("服务解析前当前车辆凭据不可用"),
                               peripheral: peripheral)
            return
        }
        appendDiagnosticLog(.photoStage(NiuFXProAllServiceResolver.diagnostic(
            descriptors, credential: credentials.protocolVersion)))
        let resolution = NiuFXProAllServiceResolver.resolve(
            characteristics: descriptors,
            credentialProtocolVersion: credentials.protocolVersion,
            allowHotspotV21: isPhoneHotspotCompatibilityProvisioning)
        switch resolution {
        case .failure(let failure):
            let reason = fxProBlockReason(for: failure)
            let detailText: String
            if case .protocolMismatch(let other) = failure {
                detailText = CWL("手机热点要求蓝牙 v21，发现 v{1}；未采用其他协议", [String(describing: (other))])
            } else {
                detailText = "\(failure.logLabel)"
            }
            let message = reason == .protocolMismatch
                ? CWL("手机热点要求蓝牙 v21（{1}）。未找到可用的 v21 通道，已停止配网。",
                      [failure.logLabel, failure.guidance])
                : CWL("手机热点要求蓝牙 v21（{1}）。{2} 未继续授权或提交配网。",
                      [failure.logLabel, failure.guidance])
            failFXProvisioning(message, reason: reason,
                               detail: detailText,
                               peripheral: peripheral)
        case .success(let resolved):
            if resolved.protocolVersion != credentials.protocolVersion {
                appendDiagnosticLog(.photoStage(
                    "手机热点要求蓝牙 v21，本次使用 v21 进行车辆授权，保留原凭据"))
            }
            guard let notify = characteristicMap[resolved.notifyServiceUUID]?[resolved.roles.notifyUUID.lowercased()],
                  let transmit = characteristicMap[resolved.transmitServiceUUID]?[resolved.roles.transmitUUID.lowercased()] else {
                failFXProvisioning(CWL("服务角色已解析但未找到对应特征对象，未继续授权或提交配网。"),
                                   reason: .serviceRoleUnavailable,
                                   detail: CWL("角色映射缺失"),
                                   peripheral: peripheral)
                return
            }
            var ticketCharacteristic: CBCharacteristic?
            switch resolved.ticket {
            case .absent:
                break
            case .present(let serviceUUID):
                guard let ticket = characteristicMap[serviceUUID]?[NiuFXProAllServiceResolver.ticketUUID] else {
                    failFXProvisioning(CWL("设备票据特征映射缺失，未继续授权或提交配网。"),
                                       reason: .ticketVerificationFailed,
                                       detail: CWL("票据特征映射缺失"),
                                       peripheral: peripheral)
                    return
                }
                ticketCharacteristic = ticket
            }
            guard let gate = provisioningGate, gate.isActive else {
                central?.cancelPeripheralConnection(peripheral)
                finishConnectionState(reason: 2)
                return
            }
            selectedService = notify.service
            characteristics = notify.service?.characteristics ?? []
            niuMatch = NiuBluetoothServiceMatch(
                serviceUUID: resolved.notifyServiceUUID,
                protocolVersion: resolved.protocolVersion,
                characteristicUUIDs: [resolved.roles.notifyUUID, resolved.roles.transmitUUID])
            inferredProtocolVersion = resolved.protocolVersion
            characteristicPairStatus = .complete
            roleResolution = .resolved(resolved.roles)
            notifyCharacteristic = notify
            transmitCharacteristic = transmit
            fxProTicketCharacteristic = ticketCharacteristic
            controllerPhase = .serviceDetected
            updateNIUSummary()
            updateNotificationUI()
            updateLocalDashboardUI()
            updateRadioDetails(for: peripheral)
            appendDiagnosticLog(.serviceMatched(
                protocolVersion: resolved.protocolVersion,
                notifyRole: true, transmitRole: true,
                acknowledgedWrite: resolved.roles.isAcknowledgedWriteAvailable))
            logFXProWriteModeIfNeeded()
            let ticketNote: String
            if ticketCharacteristic != nil {
                ticketNote = CWL("已发现（授权前只读一次）")
            } else if phoneHotspotDiscoveryModel == .fxPro2025 && resolved.protocolVersion != 21 {
                ticketNote = CWL("未发现（FX Pro 2025 无法验证车辆，配网将停止）")
            } else {
                ticketNote = CWL("未发现（使用已绑定车辆的标准授权流程）")
            }
            appendDiagnosticLog(.photoStage(
                "手机热点兼容：全服务发现完成 · 协议 v\(resolved.protocolVersion) · 通知/TX 配对就绪 · 票据特征\(ticketNote)"))
            guard gate.serviceMatched(true) else {
                if gate.isActive { reportProvisioningState(gate.state) }
                central?.cancelPeripheralConnection(peripheral)
                finishConnectionState(reason: 2)
                return
            }
            reportProvisioningState(gate.state)
            startNotifications()
        }
    }

    private func fxProTicketContext() -> NiuFXProTicketReadContext? {
        guard let gate = provisioningGate else { return nil }
        return NiuFXProTicketReadContext(connectionEpoch: connectionEpoch,
                                         notificationEpoch: notificationEpoch,
                                         gateID: gate.id)
    }

    /// Returns true when the caller must not start authorization yet (ticket
    /// read started, missing required ticket blocked or duplicate step). For
    /// eligible attempts without a ticket characteristic this returns
    /// false so the existing standard authorized flow continues unchanged.
    private func beginFXProTicketStep(peripheral: CBPeripheral) -> Bool {
        guard isPhoneHotspotCompatibilityProvisioning, let context = fxProTicketContext() else {
            return false
        }
        let hasTicket = fxProTicketCharacteristic != nil
        guard let token = fxProTicketTracker.begin(hasTicket: hasTicket, context: context) else {
            return true
        }
        guard hasTicket else {
            if phoneHotspotDiscoveryModel == .fxPro2025 && niuMatch?.protocolVersion != 21 {
                fxProTicketTracker.reset()
                appendDiagnosticLog(.photoStage(
                    "手机热点兼容：设备未提供票据特征，FX Pro 2025 未开始车辆授权或发送密码（TicketMissing）"))
                setStatus(CWL("未发现设备票据特征，已停止车辆授权与配网，不使用其他凭据。"))
                blockFXProTicketFailure(failure: .missingTicket,
                                        detail: CWL("设备未提供票据特征"),
                                        peripheral: peripheral)
                return true
            }
            appendDiagnosticLog(.photoStage(
                "手机热点兼容：未发现设备票据特征，使用已绑定车辆的标准授权流程"))
            setStatus(CWL("未发现设备票据特征，继续既有标准车辆授权…"))
            return false
        }
        guard let ticket = fxProTicketCharacteristic,
              ticket.properties.contains(.read),
              peripheral.state == .connected else {
            _ = fxProTicketTracker.fail(token: token, context: context,
                                        environmentCurrent: true, failure: .readFailed)
            blockFXProTicketFailure(failure: .readFailed,
                                    detail: CWL("票据特征不可读或连接已断开"),
                                    peripheral: peripheral)
            return true
        }
        appendDiagnosticLog(.photoStage("手机热点兼容：通知已开启，200ms 后只读读取设备票据（仅一次）"))
        setStatus(CWL("正在等待读取设备票据并核对当前车辆凭据…未开始授权或发送密码。"))
        scheduleFXProTicketReadTimeout(token: token, context: context, peripheral: peripheral)
        fxProTicketReadWorkItem?.cancel()
        let expectedTicket = ticket
        let work = DispatchWorkItem { [weak self, weak peripheral] in
            guard let self, let peripheral,
                  !self.isDisposed,
                  self.connectedPeripheral === peripheral,
                  self.fxProTicketCharacteristic === expectedTicket,
                  self.fxProTicketTracker.activeToken == token,
                  self.fxProTicketTracker.context == context,
                  case .awaitingRead = self.fxProTicketTracker.phase,
                  self.fxProTicketContext() == context,
                  self.connectionEpoch == context.connectionEpoch,
                  self.notificationEpoch == context.notificationEpoch,
                  self.notificationPhase == .listening,
                  self.isPhoneHotspotCompatibilityProvisioning,
                  self.provisioningEnvironmentIsCurrent(),
                  peripheral.state == .connected,
                  let gate = self.provisioningGate, gate.isActive else { return }
            self.fxProTicketReadWorkItem = nil
            guard expectedTicket.properties.contains(.read),
                  self.phoneHotspotDiscoveryStillCurrent() else { return }
            peripheral.readValue(for: expectedTicket)
        }
        fxProTicketReadWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: work)
        return true
    }

    private func scheduleFXProTicketReadTimeout(token: UInt64,
                                                context: NiuFXProTicketReadContext,
                                                peripheral: CBPeripheral) {
        fxProTicketTimeoutWorkItem?.cancel()
        let timeout = TimeInterval(max(3, settings.discoveryTimeoutSeconds))
        let epoch = context.connectionEpoch
        let work = DispatchWorkItem { [weak self, weak peripheral] in
            guard let self, let peripheral, !self.isDisposed,
                  self.connectionEpoch == epoch,
                  self.connectedPeripheral === peripheral,
                  let current = self.fxProTicketContext(),
                  current == context,
                  self.fxProTicketTracker.activeToken == token else { return }
            self.fxProTicketTimeoutWorkItem = nil
            guard self.isPhoneHotspotCompatibilityProvisioning,
                  self.provisioningEnvironmentIsCurrent() else {
                _ = self.fxProTicketTracker.fail(token: token, context: context,
                                                 environmentCurrent: true, failure: .timedOut)
                self.blockFXProTicketFailure(failure: nil,
                                             detail: CWL("票据读取期间车辆/账户/模式选择已变化"),
                                             peripheral: peripheral,
                                             reason: .sessionChanged)
                return
            }
            guard self.fxProTicketTracker.timeOut(token: token, context: context,
                                                  environmentCurrent: true) else { return }
            self.blockFXProTicketFailure(failure: .timedOut,
                                         detail: CWL("只读设备票据超时（{1} 秒）", [String(describing: (Int(timeout)))]),
                                         peripheral: peripheral)
        }
        fxProTicketTimeoutWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: work)
    }

    /// CoreBluetooth read response for the ticket characteristic. Always returns
    /// true for callbacks targeting the ticket characteristic so its value is
    /// never processed as a normal notification or logged.
    private func handleFXProTicketValue(_ peripheral: CBPeripheral,
                                        _ characteristic: CBCharacteristic,
                                        _ error: Error?) -> Bool {
        guard !isDisposed, connectedPeripheral === peripheral,
              connectionEpoch == notificationEpoch,
              notificationPhase == .listening,
              let ticket = fxProTicketCharacteristic,
              ticket === characteristic else { return false }
        guard case .awaitingRead = fxProTicketTracker.phase,
              let token = fxProTicketTracker.activeToken,
              let context = fxProTicketContext() else {
            // Duplicate/late ticket callback after completion or reset: absorb.
            return true
        }
        fxProTicketTimeoutWorkItem?.cancel()
        fxProTicketTimeoutWorkItem = nil
        guard isPhoneHotspotCompatibilityProvisioning,
              phoneHotspotDiscoveryStillCurrent(),
              provisioningEnvironmentIsCurrent() else {
            _ = fxProTicketTracker.fail(token: token, context: context,
                                        environmentCurrent: true, failure: .readFailed)
            blockFXProTicketFailure(failure: nil,
                                    detail: CWL("票据读取期间车辆/账户/模式选择已变化"),
                                    peripheral: peripheral,
                                    reason: .sessionChanged)
            return true
        }
        if let error {
            _ = fxProTicketTracker.complete(token: token, context: context,
                                            environmentCurrent: true,
                                            verdict: .invalid(.readFailed))
            blockFXProTicketFailure(failure: .readFailed,
                                    detail: CWL("CoreBluetooth 读取错误（错误码 {1}）", [String(describing: ((error as NSError).code))]),
                                    peripheral: peripheral)
            return true
        }
        guard let credentials = NiuKqiCredentialVault.shared.current(for: peripheral.identifier) else {
            _ = fxProTicketTracker.complete(token: token, context: context,
                                            environmentCurrent: true,
                                            verdict: .invalid(.credentialUnavailable))
            blockFXProTicketFailure(failure: .credentialUnavailable,
                                    detail: CWL("读取完成但当前账户车辆凭据不可用"),
                                    peripheral: peripheral)
            return true
        }
        let verdict = NiuFXProTicketParser.verify(characteristic.value ?? Data(),
                                                   activeAccountCredentialMac: credentials.bleMac)
        guard fxProTicketTracker.complete(token: token, context: context,
                                          environmentCurrent: true, verdict: verdict) else {
            return true
        }
        switch verdict {
        case .verified(let normalizedDID, let versionPresent):
            guard isPhoneHotspotCompatibilityProvisioning,
                  phoneHotspotDiscoveryStillCurrent(),
                  normalizedDID == credentials.normalizedMac,
                  let gate = provisioningGate, gate.isActive else {
                blockFXProTicketFailure(failure: .deviceMismatch,
                                        detail: CWL("票据验证后会话或凭据已变化"),
                                        peripheral: peripheral)
                return true
            }
            let versionNote = versionPresent ? CWL("存在") : CWL("缺失")
            appendDiagnosticLog(.photoStage(
                "手机热点兼容：设备票据已验证且与当前账户车辆凭据一致（版本字段：\(versionNote)）"))
            setStatus(CWL("设备票据已验证，继续既有加密车辆授权…"))
            liveSessionStatusLabel.isHidden = false
            if !liveSessionController.state.isActive { startLiveVehicleSession() }
        case .invalid(let failure):
            blockFXProTicketFailure(failure: failure,
                                    detail: CWL("设备票据校验拒绝"),
                                    peripheral: peripheral)
        }
        return true
    }

    private func blockFXProTicketFailure(failure: NiuFXProTicketFailure?,
                                         detail: String,
                                         peripheral: CBPeripheral,
                                         reason: NiuProvisioningBlockReason = .ticketVerificationFailed) {
        fxProTicketTimeoutWorkItem?.cancel()
        fxProTicketTimeoutWorkItem = nil
        let failureText = failure.map { "（\($0.logLabel)）：\($0.guidance)" } ?? ""
        appendDiagnosticLog(.photoStage(
            "手机热点兼容：\(detail)\(failureText)；未开始授权或提交配网（\(reason.logLabel)）"))
        let message = failure.map {
            CWL("设备票据校验未通过（{1}）：{2} 未开始车辆授权或发送配网信息。",
                [$0.logLabel, $0.guidance])
        } ?? reason.message
        if let gate = provisioningGate, gate.isActive {
            gate.fail(message, reason: reason)
            reportProvisioningState(gate.state)
        }
        central?.cancelPeripheralConnection(peripheral)
        finishConnectionState(reason: 2)
    }

    /// Ticket verification is tied to the current FX phone-hotspot connection,
    /// notification epoch, negotiated v21 protocol and exact active account
    /// credential MAC; it never supplies or overrides credentials or peer binding.
    fileprivate func fxProTicketVerifiedDIDForCurrentSession(peer: UUID,
                                                             credentials: NiuKqiCredentials) -> String? {
        guard isPhoneHotspotCompatibilityProvisioning,
              [20, 21].contains(credentials.protocolVersion),
              let peripheral = connectedPeripheral,
              peripheral.identifier == peer,
              let negotiated = niuMatch?.protocolVersion ?? inferredProtocolVersion,
              [20, 21].contains(negotiated),
              (negotiated == credentials.protocolVersion ||
               (phoneHotspotDiscoveryStillCurrent() && credentials.protocolVersion == 20 && negotiated == 21)),
              notificationPhase == .listening,
              notificationEpoch == connectionEpoch,
              let context = fxProTicketContext(),
              fxProTicketTracker.context == context,
              let verifiedDID = fxProTicketTracker.verifiedCredentialDID,
              case .verified = fxProTicketTracker.phase,
              verifiedDID == credentials.normalizedMac,
              let activeCredential = NiuKqiCredentialVault.shared.current(for: peer),
              activeCredential == credentials,
              provisioningEnvironmentIsCurrent() else { return nil }
        return verifiedDID
    }

    fileprivate func fxProTicketVerifiedForCurrentSession(peer: UUID,
                                                          credentials: NiuKqiCredentials) -> Bool {
        fxProTicketVerifiedDIDForCurrentSession(peer: peer, credentials: credentials) != nil
    }

    /// Absent tickets only. A failed ticket read or identity mismatch cannot take this path.
    fileprivate func phoneHotspotLegacyNoTicketAuthorized(peer: UUID,
                                                          credentials: NiuKqiCredentials) -> Bool {
        guard isPhoneHotspotCompatibilityProvisioning,
              fxProTicketCharacteristic == nil,
              let gate = provisioningGate, gate.isActive,
              gate.presetDigest == NiuLocalDashboardProfile.hashIdentifier(peer.uuidString),
              phoneHotspotDiscoveryStillCurrent(),
              [20, 21].contains(credentials.protocolVersion),
              let peripheral = connectedPeripheral,
              peripheral.identifier == peer,
              let negotiated = niuMatch?.protocolVersion ?? inferredProtocolVersion,
              [20, 21].contains(negotiated),
              negotiated == 21,
              NiuProvisioningCapabilityPolicy.protocolMatches(mode: gate.mode, model: phoneHotspotDiscoveryModel,
                                                            session: negotiated, credential: credentials.protocolVersion),
              notificationPhase == .listening,
              notificationEpoch == connectionEpoch,
              let context = fxProTicketContext(),
              fxProTicketTracker.context == context,
              case .legacyNoTicket = fxProTicketTracker.phase,
              let activeCredential = NiuKqiCredentialVault.shared.current(for: peer),
              activeCredential == credentials,
              provisioningEnvironmentIsCurrent() else { return false }
        return true
    }

    /// Receiver-side capability/dispatch query. Requires the already-authorized,
    /// bound live hotspot adapter created for this exact FX ticket session.
    /// Ticket verification is independent of missing wifi_navigation /
    /// sup_conf_network flags; only explicit wifi_navigation=false blocks, while
    /// explicit sup_conf_network=false stays on the manual route.
    func networkProvisioningVerifiedFXProTicket(matches setup: NiuAuthorizedNetworkSetup?) -> Bool {
        guard isPhoneHotspotCompatibilityProvisioning,
              phoneHotspotDiscoveryStillCurrent(),
              let gate = provisioningGate, gate.isActive, gate.mode == .phoneHotspot,
              let setup, let adapter = setup as? NiuHotspotAdapter,
              let hotspot = liveHotspot, (hotspot as AnyObject) === (adapter as AnyObject),
              let business = adapter.link as? NiuPhoneHotspot20,
              business.verifiedFXProTicket,
              [20, 21].contains(business.protocolVersion),
              liveSessionController.state.isAuthorized,
              liveSessionBindingMatches(),
              notificationPhase == .listening,
              notificationEpoch == connectionEpoch else { return false }
        // Receiver clears the environment closure when handing off after
        // authorization. Post-handoff trust is allowed only for this gate's
        // already-bound waiting state; pre-handoff requires the live closure.
        let environmentTrusted: Bool
        if provisioningEnvironmentCurrent == nil {
            environmentTrusted = gate.state == .waitingForNetwork
                && networkProvisioningEvidence(matches: setup)?.peerDigest == gate.presetDigest
                && NiuKqiCredentialVault.shared.selectedVehicle() == gate.accountVehicle
        } else {
            environmentTrusted = provisioningEnvironmentIsCurrent()
        }
        guard environmentTrusted,
              let peer = connectedPeripheral?.identifier,
              let credentials = NiuKqiCredentialVault.shared.current(for: peer),
              [20, 21].contains(credentials.protocolVersion),
              niuMatch?.protocolVersion == business.protocolVersion,
              (credentials.protocolVersion == business.protocolVersion ||
               (credentials.protocolVersion == 20 && business.protocolVersion == 21)),
              credentials.projectionFeatures?["wifi_navigation"] != false,
              let context = fxProTicketContext(),
              fxProTicketTracker.context == context,
              let verifiedDID = fxProTicketTracker.verifiedCredentialDID,
              case .verified = fxProTicketTracker.phase,
              verifiedDID == credentials.normalizedMac else { return false }
        return true
    }

    private func scheduleDiscoveryTimeout(for peripheral: CBPeripheral) {
        discoveryWorkItem?.cancel()
        let epoch = connectionEpoch
        let timeout = TimeInterval(settings.discoveryTimeoutSeconds)
        let work = DispatchWorkItem { [weak self, weak peripheral] in
            guard let self, let peripheral,
                  !self.isDisposed, self.connectionEpoch == epoch,
                  self.connectedPeripheral === peripheral else { return }
            let fxScoped = self.isPhoneHotspotCompatibilityProvisioning
            if let gate = self.provisioningGate, gate.isActive {
                if fxScoped {
                    self.fxProDiscoveryActive = false
                    self.characteristicWorkItem?.cancel()
                    self.characteristicWorkItem = nil
                    gate.fail(CWL("发现全部 GATT 服务超时，未继续授权或提交配网。"),
                              reason: .serviceDiscoveryFailed)
                    self.appendDiagnosticLog(.photoStage(
                        "手机热点兼容：服务发现超时，未继续授权或提交配网（\(NiuProvisioningBlockReason.serviceDiscoveryFailed.logLabel)）"))
                } else {
                    gate.fail(CWL("匹配服务与特征超时，未继续授权或发送密码。"), reason: .capabilityUnknown)
                }
                self.reportProvisioningState(gate.state)
            }
            self.setStatus(CWL("发现 GATT 服务超时，已断开并清理。"))
            self.central?.cancelPeripheralConnection(peripheral)
            self.finishConnectionState(reason: 1)
        }
        discoveryWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: work)
    }

    private func resetAfterRadioLoss() {
        cancelPhoneHotspotPollingRecovery(CWL("蓝牙不可用，已停止自动重连，请手动重试。"))
        stopScan()
        clearDevices()
        devicesStack.addArrangedSubview(makePlaceholder(CWL("蓝牙不可用，设备列表已清空。")))
        clearNIUDetection()
        if liveReconnectActive {
            abortLiveReconnect(CWL("蓝牙不可用，已停止自动重连，请手动重试。"))
            return
        }
        if let peripheral = connectedPeripheral ?? connectingPeripheral {
            central?.cancelPeripheralConnection(peripheral)
        }
        finishConnectionState(reason: 4)
        if livePhotoID != nil || imagePreparationID != nil {
            endLivePhotos(CWL("蓝牙不可用，已停止图片发送。"))
        }
    }

    private func finishConnectionState(reason: Int = 0) {
        clearWheelPairingAttempt()
        resetV21SlowPhotoSession()
        cancelDirectStartupProbe(CWL("蓝牙连接已断开，本次预检已中止；请重新点击启动。"))
        if pendingNetwork != nil || pendingFXChallengeWrite || networkWriteInFlight {
            abandonPendingNetwork()
        }
        abandonedWriteCallbacks = 0
        networkWriteInFlight = false
        pendingFXChallengeWrite = false
        pendingStandaloneFXChallenges.removeAll()
        pendingOutputJPEG = nil
        onConfirmedJPEG?(nil)
        appendDiagnosticLog(.disconnected(code: reason))
        imageTransferTimer?.cancel()
        imageTransferTimer = nil
        imageTransferGeneration += 1
        cancelVersionMismatchPrompt()
        if imagePreparationID != nil {
            imagePreparationID = nil
            (navigationProvider as? NiuBLEAuthorizedNavigationModuleProvider)?.cancelPhotoPreparation()
        }
        if authorizedIntegration.isTransferActive {
            authorizedIntegration.stop()
            if let result = authorizedIntegration.lastResult {
                appendDiagnosticLog(.photoStage(NiuBLEProjectionTransferDiagnostics.summary(
                    trace: authorizedIntegration.trace,
                    byteCount: result.byteCount,
                    chunkCount: result.chunkCount)))
            }
        }
        if sampleWriteSender != nil {
            cancelSampleWriteTest(detail: CWL("蓝牙连接已断开，已停止后续写入。"))
        }
        sampleWriteTimer?.cancel()
        sampleWriteTimer = nil
        invalidateNavigationTransport()
        connectionEpoch += 1
        connectWorkItem?.cancel(); connectWorkItem = nil
        discoveryWorkItem?.cancel(); discoveryWorkItem = nil
        characteristicWorkItem?.cancel(); characteristicWorkItem = nil
        resetFXProDiscoveryState()
        resetNotificationState(disable: true)
        kqiNavigationHandoff.invalidate()
        navigationProvider = nil
        liveAttachedNavigationSource = nil
        liveNavigationAttachSkipped = false
        roleResolution = .notChecked
        connectingPeripheral?.delegate = nil
        connectedPeripheral?.delegate = nil
        connectingPeripheral = nil
        connectedPeripheral = nil
        selectedService = nil
        characteristics.removeAll()
        controllerPhase = .disconnected
        setConnectedDeviceHash(nil)
        clearNIUDetection()
        updateLocalDashboardUI()
        disconnectButton.isHidden = true
        clear(servicesStack)
        clear(characteristicsStack)
        servicesStack.addArrangedSubview(makePlaceholder(CWL("连接设备后显示 GATT 服务。")))
        characteristicsStack.addArrangedSubview(makePlaceholder(CWL("点选服务后显示特征 UUID 与属性。")))
        radioDetailsLabel.text = CWL("未连接。连接后显示系统报告的有响应写入观察上限（不是 MTU）；仅显示，不会写入。")
        scanButton.isEnabled = central == nil || central?.state == .poweredOn
        setScanButtonTitle(CWL("重新扫描附近蓝牙设备"))
        updateWheelCaptureLiveStatus()
    }

    private func disconnectRequested() {
        cancelPhoneHotspotPollingRecovery(CWL("用户断开连接，已取消蓝牙自动重连。"))
        if presentationMode == .networkProvisioning, let gate = provisioningGate, gate.isActive, !provisioningAuthorizedNotified {
            gate.cancel()
            reportProvisioningState(.cancelled)
        }
        let wasReconnecting = liveReconnectActive || liveAutoReconnect.isRecovering
        if wasReconnecting || livePhotoID != nil || imagePreparationID != nil { stopImageTransfer() }
        guard let peripheral = connectedPeripheral ?? connectingPeripheral else {
            if wasReconnecting {
                imageStatusLabel.text = CWL("已取消自动重连并断开连接，请手动重试。")
                setStatus(CWL("已取消自动重连，请手动重试。"))
            }
            return
        }
        setStatus(CWL("正在断开并清理连接…"))
        resetNotificationState(disable: true)
        central?.cancelPeripheralConnection(peripheral)
        finishConnectionState()
        if wasReconnecting {
            imageStatusLabel.text = CWL("已取消自动重连并断开连接，请手动重试。")
        }
        setStatus(wasReconnecting ? CWL("已取消自动重连并断开连接，请手动重试。")
                                  : CWL("已断开连接，可重新扫描。"))
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard !isDisposed, connectedPeripheral === peripheral else { return }
        discoveryWorkItem?.cancel()
        discoveryWorkItem = nil
        let fxScoped = isPhoneHotspotCompatibilityProvisioning
        if let error {
            setStatus(CWL("发现 GATT 服务失败：{1}", [String(describing: (error.localizedDescription))]))
            clear(servicesStack)
            servicesStack.addArrangedSubview(makePlaceholder(CWL("未发现 GATT 服务。")))
            clearNIUDetection()
            if fxScoped {
                failFXProvisioning(CWL("发现 GATT 服务失败，未继续授权或提交配网。"),
                                   reason: .serviceDiscoveryFailed,
                                   detail: CWL("服务发现失败（错误码 {1}）", [String(describing: ((error as NSError).code))]),
                                   peripheral: peripheral)
                return
            }
            if presentationMode == .networkProvisioning {
                if let gate = provisioningGate, gate.isActive {
                    _ = gate.serviceMatched(false)
                    reportProvisioningState(gate.state)
                }
                central?.cancelPeripheralConnection(peripheral)
                finishConnectionState(reason: 2)
            }
            return
        }
        let services = peripheral.services ?? []
        for service in services {
            if let entry = NiuBluetoothServiceIdentifier.photoDiagnostic(service: service.uuid.uuidString,
                                                                         characteristics: nil) {
                appendDiagnosticLog(.photoStage(entry))
            }
        }
        clear(servicesStack)
        if services.isEmpty {
            controllerPhase = .serviceDetected
            servicesStack.addArrangedSubview(makePlaceholder(CWL("未发现 GATT 服务。")))
            setStatus(CWL("已连接，但未发现 GATT 服务。"))
            clearNIUDetection()
            if fxScoped {
                failFXProvisioning(CWL("未发现任何 GATT 服务，未继续授权或提交配网。"),
                                   reason: .serviceDiscoveryFailed,
                                   detail: CWL("服务发现结果为空"),
                                   peripheral: peripheral)
                return
            }
            if presentationMode == .networkProvisioning {
                if let gate = provisioningGate, gate.isActive {
                    _ = gate.serviceMatched(false)
                    reportProvisioningState(gate.state)
                }
                central?.cancelPeripheralConnection(peripheral)
                finishConnectionState(reason: 2)
            }
            return
        }
        for service in services {
            let button = makeRowButton(CWL("{1}\n{2} · 点击发现特征", [String(describing: (service.uuid.uuidString)), String(describing: (service.isPrimary ? CWL("主服务") : CWL("次服务")))]))
            button.addAction(UIAction { [weak self] _ in self?.discoverCharacteristics(of: service) }, for: .touchUpInside)
            servicesStack.addArrangedSubview(button)
        }
        let match = NiuBluetoothServiceIdentifier.match(serviceUUIDs: services.map { $0.uuid.uuidString })
        controllerPhase = .serviceDetected
        if fxScoped {
            guard let gate = provisioningGate, gate.isActive else {
                central?.cancelPeripheralConnection(peripheral)
                finishConnectionState(reason: 2)
                return
            }
            resetFXProDiscoveryState()
            let discoverySettings = NiuVideoSettings.load()
            phoneHotspotDiscoveryModel = discoverySettings.model
            phoneHotspotDiscoveryPreset = discoverySettings.preset
            phoneHotspotDiscoveryMode = NiuWifiLinkSettings.load().mode
            fxProDiscoveryActive = true
            fxProDiscoveryPendingServices = Set(services.map { ObjectIdentifier($0) })
            fxProDiscoveredByService = [:]
            appendDiagnosticLog(.photoStage("手机热点兼容：发现 \(services.count) 个 GATT 服务，开始全服务特征发现"))
            setStatus(CWL("正在检查全部 {1} 个 GATT 服务的通知/TX 特征与设备票据…", [String(describing: (services.count))]))
            for service in services {
                peripheral.discoverCharacteristics(nil, for: service)
            }
            characteristicWorkItem?.cancel()
            let timeout = TimeInterval(settings.discoveryTimeoutSeconds)
            let epoch = connectionEpoch
            let work = DispatchWorkItem { [weak self, weak peripheral] in
                guard let self, let peripheral, !self.isDisposed,
                      self.connectionEpoch == epoch,
                      self.connectedPeripheral === peripheral,
                      self.isPhoneHotspotCompatibilityProvisioning,
                      self.fxProDiscoveryActive else { return }
                self.characteristicWorkItem = nil
                self.fxProDiscoveryActive = false
                self.failFXProvisioning(CWL("发现全部 GATT 服务特征超时，未继续授权或提交配网。"),
                                        reason: .serviceDiscoveryFailed,
                                        detail: CWL("全服务特征发现超时"),
                                        peripheral: peripheral)
            }
            characteristicWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: work)
            return
        }
        updateNIUDetection(match)
        if presentationMode == .networkProvisioning {
            guard let gate = provisioningGate, match != nil, gate.serviceMatched(true),
                  let matched = match,
                  let service = services.first(where: { $0.uuid.uuidString.lowercased() == matched.serviceUUID.lowercased() }) else {
                if let gate = provisioningGate, gate.isActive { _ = gate.serviceMatched(false) }
                if let gate = provisioningGate { reportProvisioningState(gate.state) }
                central?.cancelPeripheralConnection(peripheral)
                finishConnectionState(reason: 2)
                return
            }
            reportProvisioningState(gate.state)
            discoverCharacteristics(of: service)
            return
        }
        if let match,
           let service = services.first(where: { $0.uuid.uuidString.lowercased() == match.serviceUUID.lowercased() }) {
            setStatus(CWL("已发现 {1} 个 GATT 服务，自动检查小牛配套特征…", [String(describing: (services.count))]))
            discoverCharacteristics(of: service)
        } else {
            setStatus(CWL("已发现 {1} 个 GATT 服务。点选服务只发现特征；通知需在小牛服务特征中手动开启，不写入。", [String(describing: (services.count))]))
        }
    }

    private func discoverCharacteristics(of service: CBService) {
        guard !isDisposed, let peripheral = connectedPeripheral else { return }
        if let match = niuMatch,
           service.uuid.uuidString.lowercased() == match.serviceUUID.lowercased() {
            switch notificationPhase {
            case .subscribing, .listening, .stopping:
                setStatus(CWL("通知已开启或正在切换，请先停止通知再重新发现小牛服务。"))
                return
            default:
                break
            }
        }
        selectedService = service
        characteristics.removeAll()
        clear(characteristicsStack)
        characteristicsStack.addArrangedSubview(makePlaceholder(CWL("正在发现特征…")))
        characteristicWorkItem?.cancel()
        let timeout = TimeInterval(settings.discoveryTimeoutSeconds)
        if let match = niuMatch,
           service.uuid.uuidString.lowercased() == match.serviceUUID.lowercased() {
            if notificationPhase != .off {
                resetNotificationState(disable: false)
            }
            characteristicPairStatus = .notChecked
            roleResolution = .notChecked
            notifyCharacteristic = nil
            transmitCharacteristic = nil
            updateNIUSummary()
            updateNotificationUI()
        }
        setStatus(CWL("正在发现服务 {1} 的特征…（{2} 秒超时）", [String(describing: (service.uuid.uuidString)), String(describing: (Int(timeout)))]))
        peripheral.discoverCharacteristics(nil, for: service)
        let epoch = connectionEpoch
        let work = DispatchWorkItem { [weak self, weak peripheral] in
            guard let self, let peripheral,
                  !self.isDisposed, self.connectionEpoch == epoch,
                  self.connectedPeripheral === peripheral else { return }
            self.selectedService = nil
            self.clear(self.characteristicsStack)
            self.characteristicsStack.addArrangedSubview(self.makePlaceholder(CWL("发现特征超时。")))
            self.setStatus(CWL("发现特征超时，未继续读取或写入；通知未开启。"))
            if self.presentationMode == .networkProvisioning {
                if let gate = self.provisioningGate, gate.isActive {
                    _ = gate.serviceMatched(false)
                    self.reportProvisioningState(gate.state)
                }
                self.central?.cancelPeripheralConnection(peripheral)
                self.finishConnectionState(reason: 2)
            }
        }
        characteristicWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: work)
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didDiscoverCharacteristicsFor service: CBService,
                    error: Error?) {
        guard !isDisposed, connectedPeripheral === peripheral else { return }
        if error == nil, let entry = NiuBluetoothServiceIdentifier.photoDiagnostic(
            service: service.uuid.uuidString,
            characteristics: service.characteristics?.map { ($0.uuid.uuidString, $0.properties.rawValue) }) {
            appendDiagnosticLog(.photoStage(entry))
        }
        if fxProDiscoveryActive, isPhoneHotspotCompatibilityProvisioning,
           fxProDiscoveryPendingServices.contains(ObjectIdentifier(service)) {
            fxProDiscoveryPendingServices.remove(ObjectIdentifier(service))
            if let error {
                characteristicWorkItem?.cancel()
                characteristicWorkItem = nil
                failFXProvisioning(CWL("发现 GATT 服务特征失败，未继续授权或提交配网。"),
                                   reason: .serviceDiscoveryFailed,
                                   detail: CWL("特征发现失败（错误码 {1}）", [String(describing: ((error as NSError).code))]),
                                   peripheral: peripheral)
                return
            }
            fxProDiscoveredByService[ObjectIdentifier(service)] = service.characteristics ?? []
            guard fxProDiscoveryPendingServices.isEmpty else { return }
            characteristicWorkItem?.cancel()
            characteristicWorkItem = nil
            fxProDiscoveryActive = false
            finishFXAllServiceDiscovery(peripheral: peripheral)
            return
        }
        guard selectedService?.uuid == service.uuid else { return }
        characteristicWorkItem?.cancel()
        characteristicWorkItem = nil
        if let error {
            setStatus(CWL("发现特征失败：{1}", [String(describing: (error.localizedDescription))]))
            clear(characteristicsStack)
            characteristicsStack.addArrangedSubview(makePlaceholder(CWL("未发现特征。")))
            if presentationMode == .networkProvisioning {
                if let gate = provisioningGate, gate.isActive {
                    _ = gate.serviceMatched(false)
                    reportProvisioningState(gate.state)
                }
                central?.cancelPeripheralConnection(peripheral)
                finishConnectionState(reason: 2)
            }
            return
        }
        characteristics = service.characteristics ?? []
        clear(characteristicsStack)
        if characteristics.isEmpty {
            characteristicsStack.addArrangedSubview(makePlaceholder(CWL("该服务没有可发现的特征。")))
        } else {
            for characteristic in characteristics {
                let label = UILabel()
                label.font = .preferredFont(forTextStyle: .footnote)
                label.textColor = .secondaryLabel
                label.numberOfLines = 0
                label.text = "\(characteristic.uuid.uuidString)\n\(propertyText(characteristic.properties))"
                characteristicsStack.addArrangedSubview(label)
            }
        }
        updateNIUPairStatus(for: service)
        if let match = niuMatch,
           service.uuid.uuidString.lowercased() == match.serviceUUID.lowercased() {
            refreshCharacteristicRoles(for: service, peripheral: peripheral)
            updateWheelCaptureLiveStatus()
            if presentationMode == .networkProvisioning {
                guard let gate = provisioningGate, roleResolution.roles != nil,
                      notifyCharacteristic != nil else {
                    if let gate = provisioningGate, gate.isActive {
                        _ = gate.serviceMatched(false)
                        reportProvisioningState(gate.state)
                    }
                    central?.cancelPeripheralConnection(peripheral)
                    finishConnectionState(reason: 2)
                    return
                }
                guard notificationPhase != .listening, notificationPhase != .subscribing else { return }
                startNotifications()
                return
            }
            if presentationMode == .projectionExperiment {
                guard !liveReconnectActive, notificationPhase == .off,
                      roleResolution.roles != nil, notifyCharacteristic != nil else { return }
                recordConnection("蓝牙图片：已识别仪表服务，正在自动订阅通知")
                startNotifications()
                return
            }
            if presentationMode == .singleImageTest {
                guard roleResolution.roles != nil, notifyCharacteristic != nil,
                      NiuBLEPreset.selected?.digest == NiuLocalDashboardProfile.hashIdentifier(peripheral.identifier.uuidString),
                      NiuKqiCredentialVault.shared.current(for: peripheral.identifier) != nil else {
                    setStatus(CWL("仪表未匹配或通知不可用，请检查蓝牙预设。"))
                    return
                }
                guard notificationPhase == .off else { return }
                recordConnection("蓝牙图片：已匹配当前车辆，正在订阅仪表通知")
                startNotifications()
                return
            }
            if presentationMode == .wheelAuxiliary {
                let bound = NiuKqiCredentialVault.shared.boundPeerDigest()
                guard roleResolution.roles != nil, notifyCharacteristic != nil,
                      NiuBLEPreset.selected?.digest == NiuLocalDashboardProfile.hashIdentifier(peripheral.identifier.uuidString),
                      NiuKqiCredentialVault.shared.current(for: peripheral.identifier) != nil,
                      bound == nil || bound == NiuLocalDashboardProfile.hashIdentifier(peripheral.identifier.uuidString) else {
                    setStatus(CWL("仪表未匹配或通知不可用，已停止魔术轮辅助连接。"))
                    return
                }
                guard notificationPhase == .off else { return }
                prepareWheelNotifications(peripheral)
                return
            }
            setStatus(CWL("已发现 {1} 个特征。仅枚举 UUID 与属性；不读取、不写入，通知需手动开启。", [String(describing: (characteristics.count))]))
        } else {
            updateRadioDetails(for: peripheral)
            updateNotificationUI()
            setStatus(CWL("已发现 {1} 个特征。仅枚举 UUID 与属性；不读取、不写入。", [String(describing: (characteristics.count))]))
        }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didUpdateNotificationStateFor characteristic: CBCharacteristic,
                    error: Error?) {
        guard !isDisposed,
              connectedPeripheral === peripheral,
              connectionEpoch == notificationEpoch,
              let match = niuMatch,
              characteristic.service?.uuid.uuidString.lowercased() == match.serviceUUID.lowercased(),
              let notify = notifyCharacteristic,
              notify === characteristic else { return }
        notificationWorkItem?.cancel()
        notificationWorkItem = nil
        let wasEnabling: Bool?
        switch notificationPhase {
        case .subscribing: wasEnabling = true
        case .stopping: wasEnabling = false
        default: wasEnabling = nil
        }
        let elapsed = consumeNotificationRequestElapsed()
        if let error {
            notificationListeningMarker = nil
            if let enabling = wasEnabling {
                appendDiagnosticLog(.notificationFailed(enable: enabling,
                                                        elapsedMilliseconds: elapsed,
                                                        errorCode: (error as NSError).code))
            }
            failNotificationState(error.localizedDescription)
            return
        }
        switch notificationPhase {
        case .subscribing:
            guard characteristic.isNotifying else {
                notificationListeningMarker = nil
                failNotificationState(CWL("设备未开启通知"))
                return
            }
            appendDiagnosticLog(.notificationConfirmed(enable: true,
                                                       elapsedMilliseconds: elapsed))
            notificationPhase = .listening
            notificationListeningMarker = (epoch: connectionEpoch,
                                           uptime: ProcessInfo.processInfo.systemUptime)
            refreshAuthorizedSessionBinding()
            updateWheelStatus()
            if presentationMode == .singleImageTest || presentationMode == .wheelAuxiliary ||
                presetImageAuthorizationEpoch == connectionEpoch {
                presetImageAuthorizationEpoch = nil
                guard NiuBLEPreset.selected?.digest == NiuLocalDashboardProfile.hashIdentifier(peripheral.identifier.uuidString),
                      NiuKqiCredentialVault.shared.current(for: peripheral.identifier) != nil else {
                    setStatus(CWL("车辆或预设已变化，请重新连接仪表。"))
                    return
                }
                setStatus(CWL("预设仪表已连接"))
                liveSessionStatusLabel.isHidden = false
                if !liveSessionController.state.isActive { startLiveVehicleSession() }
            } else if presentationMode == .networkProvisioning {
                let label = provisioningCredentialLabel(for: peripheral.identifier)
                guard let gate = provisioningGate,
                      gate.notificationsEnabled(
                        credentialLabel: label,
                        selectedPresetDigest: NiuBLEPreset.selected?.digest,
                        accountVehicle: NiuKqiCredentialVault.shared.selectedVehicle() ?? "",
                        environmentCurrent: provisioningEnvironmentIsCurrent(),
                        currentBoundPeerDigest: NiuKqiCredentialVault.shared.boundPeerDigest()
                      ) else {
                    let state = provisioningGate?.state ?? .failed(CWL("没有有效的配网授权会话。"))
                    central?.cancelPeripheralConnection(peripheral)
                    finishConnectionState(reason: 2)
                    reportProvisioningState(state)
                    return
                }
                liveSessionStatusLabel.isHidden = false
                reportProvisioningState(gate.state)
                var ticketStepHandled = false
                if isPhoneHotspotCompatibilityProvisioning {
                    ticketStepHandled = beginFXProTicketStep(peripheral: peripheral)
                }
                if !ticketStepHandled, !liveSessionController.state.isActive {
                    startLiveVehicleSession()
                }
            } else {
                setStatus(CWL("通知已开启，仅显示包数与字节数；业务会话未接入。"))
            }
            if notificationTestPhase == .subscribing {
                notificationTestPhase = .observing
                scheduleNotificationTestObservation(epoch: connectionEpoch)
            }
        case .stopping:
            guard !characteristic.isNotifying else {
                failNotificationState(CWL("设备未停止通知"))
                return
            }
            appendDiagnosticLog(.notificationConfirmed(enable: false,
                                                       elapsedMilliseconds: elapsed))
            notificationListeningMarker = nil
            notificationPhase = .stopped
            notificationPacketCount = 0
            notificationByteCount = 0
            if notificationTestPhase == .stopping {
                finishNotificationTest(.succeeded,
                                       packets: notificationTestObservedPackets,
                                       bytes: notificationTestObservedBytes,
                                       detail: nil)
            }
        case .listening:
            guard !characteristic.isNotifying else { return }
            if notificationTestPhase == .observing {
                notificationTestObservedPackets = notificationPacketCount
                notificationTestObservedBytes = notificationByteCount
            }
            notificationListeningMarker = nil
            notificationPhase = .stopped
            notificationPacketCount = 0
            notificationByteCount = 0
            invalidateNavigationTransport()
            appendDiagnosticLog(.notificationConfirmed(enable: false, elapsedMilliseconds: 0))
            if notificationTestPhase == .observing {
                finishNotificationTest(.failed,
                                       packets: notificationTestObservedPackets,
                                       bytes: notificationTestObservedBytes,
                                       detail: CWL("设备在观察期间自行停止通知，测试未通过。"))
            }
            setStatus(CWL("设备已停止通知；业务会话仍未接入。"))
        default:
            return
        }
        updateNotificationUI()
        if notificationPhase == .listening {
            rebuildNavigationTransport()
        }
        refreshAuthorizedSessionBinding()
        updateWheelStatus()
        updateWheelCaptureLiveStatus()
        updateImageTransferControls()
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didUpdateValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        if connectedPeripheral === peripheral, let raw = characteristic.value, !raw.isEmpty {
            RawPacketTrace.shared.recordBLE(tx: false, data: raw)
        }
        if handleFXProTicketValue(peripheral, characteristic, error) { return }
        guard !isDisposed,
              connectedPeripheral === peripheral,
              connectionEpoch == notificationEpoch,
              notificationPhase == .listening,
              let match = niuMatch,
              characteristic.service?.uuid.uuidString.lowercased() == match.serviceUUID.lowercased(),
              let notify = notifyCharacteristic,
              notify === characteristic,
              characteristic.isNotifying else { return }
        if let error {
            failNotificationState(error.localizedDescription)
            return
        }
        notificationPacketCount += 1
        notificationByteCount += max(0, characteristic.value?.count ?? 0)
        appendDiagnosticLog(.notifications(count: 1,
                                           bytes: max(0, characteristic.value?.count ?? 0)))
        updateNotificationUI()
        // Capture every real notification before any authorization/business gate.
        // Guard first so capture OFF performs no vault/Keychain read per RX.
        // V20 observations are recorded here; UI entries stay redacted while export includes raw bytes.
        if NiuWheelCapture.shared.isCapturing {
            let value = characteristic.value ?? Data()
            NiuWheelCapture.shared.record(
                value: value,
                protocolVersion: match.protocolVersion,
                canBus: captureCanBusForCurrentConnection(),
                notificationState: CWL("监听中"),
                compatibilityEligible: value.count == 20 && nxtHyperWheelCompatibilityEligible)
        }
        // A wheel event is independent of any in-flight AP query or image receipt.
        if let value = characteristic.value {
            if let command = NiuWheelDecoder.dashboardNotification(value) {
                deliverDecodedWheelCommand(command)
                return
            }
            if value.count == 20,
               nxtHyperWheelCompatibilityEligible,
               let command = NiuWheelDecoder.nxtHyperCompatibilityNotification(value) {
                deliverDecodedWheelCommand(command)
                return
            }
        }
        var demuxedValue: Data?
        if let owner = liveHotspot?.link as? NiuPhoneHotspot20,
           owner.phoneHotspotObservingReadOnly,
           let value = characteristic.value {
            let events = owner.consumeObservedPhoneHotspotNotification(value)
            // Empty events means bytes were buffered as an incomplete frame;
            // never hand a partial prefix to another parser.
            guard !events.isEmpty else { return }
            var challengeValue: Data?
            var passthroughValue: Data?
            var consumedByFrame = false
            for event in events {
                switch event {
                case .malformed:
                    if owner.invalidatePhoneHotspotObservation() {
                        appendDiagnosticLog(.photoStage(
                            "手机热点兼容：只读观察期间收到畸形回执或混合帧，已使本次观察失效并阻止自动启动"))
                    }
                    if let request = pendingNetwork, request.op.isQuery {
                        finishNetwork(nil)
                    }
                    return
                case .setup(let frame):
                    consumedByFrame = true
                    let setupEvent = owner.handleLatePhoneHotspotSetupFrame(frame)
                    switch setupEvent {
                    case .invalidated(let reason):
                        appendDiagnosticLog(.photoStage(
                            "手机热点兼容：只读观察期间收到迟到拒绝/忙/异常或畸形回执（\(phoneHotspotInvalidationLabel(reason))），已使本次观察失效并阻止自动启动"))
                        if let request = pendingNetwork, request.op.isQuery {
                            finishNetwork(nil)
                        }
                        return
                    case .acknowledged:
                        appendDiagnosticLog(.photoStage("手机热点兼容：只读观察期间收到迟到明确确认（不重发密码）"))
                    case .none, .partial:
                        break
                    }
                case .projectionNotice:
                    consumedByFrame = true
                    appendDiagnosticLog(.photoStage("手机热点：收到仪表主动状态通知，继续轮询确认地址"))
                case .status(let frame):
                    consumedByFrame = true
                    if let request = pendingNetwork, request.op.isQuery,
                       request.op.fxPhoneCompatibility {
                        if request.reply == nil {
                            request.reply = request.op.receive(frame)
                            if request.reply != nil {
                                if owner.lastPhoneQueryResult != request.op.result {
                                    owner.lastPhoneQueryResult = request.op.result
                                    let detail: String
                                    switch request.op.result {
                                    case .abnormalCode(let code), .statusCode(let code): detail = CWL("状态码 {1}", [String(describing: (code))])
                                    case .rejected: detail = CWL("未解析到可用地址字段")
                                    case .wifiOccupied, .bluetoothOccupied: detail = CWL("通道占用")
                                    case .success: detail = CWL("收到地址或网络状态字段")
                                    case .pending: detail = CWL("等待完整响应")
                                    }
                                    appendDiagnosticLog(.photoStage("手机热点状态查询 · \(frame.count) 字节 · \(detail)"))
                                }
                                finishNetworkIfReady(request)
                            }
                        }
                    }
                case .challenge(let frame):
                    challengeValue = frame
                case .passthrough(let data):
                    if passthroughValue == nil {
                        passthroughValue = data
                    } else {
                        passthroughValue?.append(data)
                    }
                }
            }
            if let challengeValue = challengeValue {
                demuxedValue = challengeValue
            } else if let passthroughValue = passthroughValue {
                demuxedValue = passthroughValue
            } else if consumedByFrame {
                return
            } else {
                return
            }
        }
        let incomingValue = demuxedValue ?? characteristic.value
        if let request = pendingNetwork {
            if request.op.fxPhoneCompatibility {
                guard request.primaryWriteSent ||
                    (request.owner.phoneHotspotCompatibilityAttemptStillSelected && !request.op.isQuery &&
                     incomingValue.map({ NiuHotspotSecondaryChallenge.isCandidate($0) }) == true) else {
                    // Preparation replies are unrelated to the credential setup.
                    return
                }
                if let value = incomingValue,
                   NiuHotspotSecondaryChallenge.isCandidate(value) {
                    guard NiuHotspotSecondaryChallenge.isValidChallenge(value) else {
                        // Malformed challenge: never answer and abort immediately.
                        request.malformedResponse = true
                        if request.owner.invalidatePhoneHotspotObservation() {
                            appendDiagnosticLog(.photoStage("手机热点兼容：轮询期间收到畸形二次挑战，已使观察失效并中止"))
                        }
                        if !request.op.isQuery {
                            appendDiagnosticLog(.photoStage("手机热点兼容：收到畸形二次挑战，未回应并中止（不重试）"))
                        }
                        finishNetwork(nil)
                        return
                    }
                    if request.owner.hasAnsweredFXChallenge(value) ||
                        request.pendingSecondaryChallenges.contains(value) {
                        // Deduplicate repeated challenges without interrupting writes.
                        if !request.op.isQuery {
                            appendDiagnosticLog(.photoStage("手机热点兼容：重复二次挑战已忽略（不重复回应）"))
                        }
                        return
                    }
                    guard !request.owner.fxChallengeLimitReached else {
                        // Never let a new challenge exceed the per-attempt cap;
                        // abort because the vehicle expects an unanswered reply.
                        request.malformedResponse = true
                        _ = request.owner.invalidatePhoneHotspotObservation()
                        if !request.op.isQuery {
                            appendDiagnosticLog(.photoStage("手机热点兼容：二次挑战超过次数上限，未回应并中止（不重试）"))
                        }
                        finishNetwork(nil)
                        return
                    }
                    if request.phoneHotspotTimedSetup {
                        // Compatibility setup holds queued challenges until 200 ms
                        // after credential write completion, then serves serially.
                        guard request.owner.fxChallengeCount + request.pendingSecondaryChallenges.count
                            < NiuHotspotChallengeGate.maximumChallenges else {
                            request.malformedResponse = true
                            _ = request.owner.invalidatePhoneHotspotObservation()
                            if !request.op.isQuery {
                                appendDiagnosticLog(.photoStage("手机热点兼容：待回应二次挑战达到上限，未回应并中止（不重试）"))
                            }
                            finishNetwork(nil)
                            return
                        }
                        request.pendingSecondaryChallenges.append(value)
                        if !request.op.isQuery {
                            appendDiagnosticLog(.photoStage("手机热点兼容：收到二次挑战，已排队等待 200ms 窗口或当前写入完成（不重发密码）"))
                        }
                        serviceFXPro2025Timing(request)
                        return
                    }
                    if request.secondaryChallengeWriteInFlight || !request.written {
                        // Queue distinct valid challenges for serialized delivery
                        // after the current write callback completes, capped at
                        // the per-attempt maximum including already answered ones.
                        if request.owner.fxChallengeCount + request.pendingSecondaryChallenges.count
                            < NiuHotspotChallengeGate.maximumChallenges {
                            request.pendingSecondaryChallenges.append(value)
                            if !request.op.isQuery {
                                appendDiagnosticLog(.photoStage("手机热点兼容：收到二次挑战，已排队等待当前写入完成（不重发密码）"))
                            }
                        } else {
                            request.malformedResponse = true
                            _ = request.owner.invalidatePhoneHotspotObservation()
                            if !request.op.isQuery {
                                appendDiagnosticLog(.photoStage("手机热点兼容：待回应二次挑战达到上限，未回应并中止（不重试）"))
                            }
                            finishNetwork(nil)
                        }
                        return
                    }
                    if request.secondaryChallengeHandled {
                        if !request.op.isQuery {
                            appendDiagnosticLog(.photoStage("手机热点兼容：二次挑战已处理，忽略重复回调"))
                        }
                        return
                    }
                    respondToSecondaryChallenge(request, value)
                    return
                }
                if request.reply == nil, let value = incomingValue {
                    request.reply = request.op.receive(value)
                    if !request.op.isQuery, request.reply != nil {
                        let resultLabel: String
                        switch request.op.result {
                        case .success: resultLabel = CWL("成功确认")
                        case .statusCode(let code): resultLabel = CWL("状态码 {1}", [String(describing: (code))])
                        case .wifiOccupied: resultLabel = CWL("Wi-Fi 通道占用")
                        case .bluetoothOccupied: resultLabel = CWL("蓝牙通道占用")
                        case .abnormalCode(let code): resultLabel = CWL("异常状态码 {1}", [String(describing: (code))])
                        case .rejected: resultLabel = CWL("拒绝")
                        case .pending: resultLabel = CWL("待确认")
                        }
                        appendDiagnosticLog(.photoStage("手机热点兼容：收到车辆回执（\(resultLabel)）；不会自动重发密码"))
                    }
                    if request.phoneHotspotTimedSetup {
                        serviceFXPro2025Timing(request)
                    } else {
                        finishNetworkIfReady(request)
                    }
                }
                return
            }
            if request.reply == nil, let value = incomingValue {
                request.reply = request.op.receive(value)
                if request.written, let reply = request.reply { finishNetwork(reply) }
            }
            return
        }
        if let value = incomingValue, kqiAuth == nil, instructionPending == nil,
           abandonedWriteCallbacks == 0,
           let owner = liveHotspot?.link as? NiuPhoneHotspot20,
           owner.phoneHotspotCompatibilityAttemptStillSelected,
           !owner.phoneHotspotObservationInvalidated,
           owner.phoneHotspotObservingReadOnly,
           NiuHotspotSecondaryChallenge.isCandidate(value) {
            if !NiuHotspotSecondaryChallenge.isValidChallenge(value) {
                if owner.invalidatePhoneHotspotObservation() {
                    appendDiagnosticLog(.photoStage("手机热点兼容：轮询间隙收到畸形二次挑战，已使观察失效并阻止自动启动"))
                }
                return
            }
            if !owner.hasAnsweredFXChallenge(value), owner.fxChallengeLimitReached {
                if owner.invalidatePhoneHotspotObservation() {
                    appendDiagnosticLog(.photoStage("手机热点兼容：轮询间隙二次挑战超过次数上限，已使观察失效"))
                }
                return
            }
        }
        if let value = incomingValue, kqiAuth == nil, instructionPending == nil,
           abandonedWriteCallbacks == 0,
           let owner = liveHotspot?.link as? NiuPhoneHotspot20,
           owner.phoneHotspotCompatibilityAttemptStillSelected,
           !owner.phoneHotspotObservationInvalidated,
           owner.writeAuthorizationValid, owner.navigationIdle,
           NiuHotspotSecondaryChallenge.isValidChallenge(value),
           !owner.hasAnsweredFXChallenge(value), !owner.fxChallengeLimitReached,
           liveSessionBindingMatches() {
            guard !pendingStandaloneFXChallenges.contains(value) else { return }
            if pendingFXChallengeWrite {
                // Serialize one additional distinct challenge behind the
                // currently in-flight standalone reply.
                if pendingStandaloneFXChallenges.isEmpty {
                    pendingStandaloneFXChallenges.append(value)
                }
                return
            }
            guard !networkWriteInFlight, pendingStandaloneFXChallenges.isEmpty,
                  let peer = connectedPeripheral, peer.state == .connected,
                  let tx = transmitCharacteristic,
                  let reply = owner.takeFXSecondaryChallengeReply(value) else { return }
            let plan: NetworkWritePlan
            switch networkWritePlan(for: tx, peer: peer, frameCount: reply.count) {
            case .success(let selected):
                plan = selected
            case .failure(let failure):
                if isPhoneHotspotCompatibilityProvisioning {
                    logFXProWriteFailure("手机热点兼容：独立二次挑战回应写入前校验失败", failure)
                }
                pendingStandaloneFXChallenges.removeAll()
                return
            }
            pendingFXChallengeWrite = true
            networkWriteInFlight = true
            peer.writeNiuPacket(reply, for: tx, type: plan.type)
            if plan.mode == .withoutResponse {
                handleTransportWriteCompletion(peer, characteristic: tx, error: nil,
                                               transportConfirmed: false)
            }
            return
        }
        if instructionPending != nil, let value = incomingValue {
            appendDiagnosticLog(.frame(direction: .rx, bytes: value.count, hex: "—"))
            if NiuInstructionFrame.isAck(value) {
                finishInstruction(.acknowledged)
                return
            }
            if NiuInstructionFrame.isError(value) {
                finishInstruction(.rejected)
                return
            }
        }
        if let value = incomingValue, let auth = kqiAuth {
            appendDiagnosticLog(.frame(direction: .rx, bytes: value.count, hex: "—"))
            let waitingForWrite = kqiAuthRun.map {
                $0.isPacing || $0.firstFrameSentAt == nil || $0.lastWriteAt == nil
            } ?? true
            if !waitingForWrite, let step = auth.accept(value) {
                let now = ProcessInfo.processInfo.systemUptime
                let kind = NiuKqiAuthLogReplyKind.classify(value)
                kqiAuthTimeout?.invalidate()
                kqiAuthTimeout = nil
                if var run = kqiAuthRun {
                    run.lastReplyAt = now
                    run.lastReplyKind = kind
                    if let sentAt = run.lastWriteAt {
                        run.writeToReplyMilliseconds = kqiMilliseconds(from: sentAt, to: now)
                    }
                    run.phase = .reply
                    kqiAuthRun = run
                    appendKqiAuthDiagnostic(run)
                }
                switch step {
                case .write(let frameHex):
                    scheduleKqiAuthWrite(frameHex, isSecond: true)
                    return
                case .done(let result):
                    finishKqiAuth(result, failureOutcome: .abnormal)
                    return
                }
            }
        }
        if let raw = incomingValue, kqiAuth == nil, Self.addressOwner === self,
           liveSessionController.state.isAuthorized, liveSessionBindingMatches(),
           let value = NiuProjectionStatusDecoder.field(from: raw) {
            var state: NiuHotspotState = .unknown
            let now = ProcessInfo.processInfo.systemUptime
            let decoded = NiuProjectionStatusDecoder.decode(value, onProgress: { state = $0 })
            if case .success(let snapshot) = decoded, snapshot.hotspotState == .connected {
                addressObservation = (snapshot.serverIPv4, now, snapshot.reportsTCPReady, state)
            } else {
                addressObservation = (nil, now, false, state)
            }
        }
        if let value = incomingValue, let transport = navigationTransport {
            transport.deliverNotification(value, generation: navigationGeneration)
        }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didWriteValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        precondition(Thread.isMainThread)
        if abandonedWriteCallbacks > 0, characteristic === transmitCharacteristic,
           connectedPeripheral === peripheral, notificationEpoch == connectionEpoch {
            abandonedWriteCallbacks -= 1
            return
        }
        handleTransportWriteCompletion(peripheral, characteristic: characteristic, error: error,
                                       transportConfirmed: error == nil)
    }

    private func handleTransportWriteCompletion(_ peripheral: CBPeripheral,
                                                characteristic: CBCharacteristic,
                                                error: Error?,
                                                transportConfirmed: Bool = true) {
        precondition(Thread.isMainThread)
        if let request = pendingNetwork, characteristic === transmitCharacteristic,
           connectedPeripheral === peripheral, notificationEpoch == connectionEpoch {
            guard networkWriteInFlight else { return }
            networkWriteInFlight = false
            if let error {
                if request.op.fxPhoneCompatibility, !request.op.isQuery {
                    let code = (error as NSError).code
                    if request.awaitingPreparationWrite {
                        appendDiagnosticLog(.photoStage(
                            "手机热点兼容：初始化帧 \(request.nextPreparationIndex)/\(request.preparationFrames.count) 写入失败（错误码 \(code)），中止且未重试"))
                    } else if request.secondaryChallengeWriteInFlight {
                        appendDiagnosticLog(.photoStage("手机热点兼容：二次挑战回应写入失败（错误码 \(code)），中止且未重试"))
                    } else if !request.written {
                        appendDiagnosticLog(.photoStage("手机热点兼容：密码帧写入失败（错误码 \(code)），中止且未重试"))
                    } else {
                        appendDiagnosticLog(.photoStage("手机热点兼容：后续写入失败（错误码 \(code)），中止且未重试"))
                    }
                }
                request.secondaryChallengeWriteInFlight = false
                request.secondaryChallengeHandled = false
                finishNetwork(nil)
                return
            }
            if request.awaitingPreparationWrite {
                request.awaitingPreparationWrite = false
                if request.op.fxPhoneCompatibility, !request.op.isQuery {
                    let status = transportConfirmed
                        ? CWL("写入完成") : CWL("无响应写入仅已排队（未获得写入确认）")
                    appendDiagnosticLog(.photoStage(
                        "手机热点兼容：初始化帧 \(request.nextPreparationIndex)/\(request.preparationFrames.count) \(status)，\(Int(NiuHotspot20.fxPreparationSpacing * 1000))ms 后顺序继续"))
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + NiuHotspot20.fxPreparationSpacing) { [weak self, weak request] in
                    guard let self, let request, self.pendingNetwork === request else { return }
                    self.writeNextFXSetupStep(request)
                }
                return
            }
            if request.op.fxPhoneCompatibility {
                if !request.written {
                    request.written = true
                    let now = ProcessInfo.processInfo.systemUptime
                    if transportConfirmed {
                        request.credentialWriteState = .confirmed
                    } else {
                        request.credentialWriteState = .enqueuedWithoutResponse
                    }
                    if !request.op.isQuery {
                        if transportConfirmed {
                            appendDiagnosticLog(.photoStage("手机热点兼容：密码帧写入完成，等待车辆明确回执或二次挑战（不重发密码）"))
                        } else {
                            appendDiagnosticLog(.photoStage("手机热点兼容：无响应写入仅已提交队列（未获得写入确认，不视为成功），等待车辆回执且不重发密码"))
                        }
                    }
                    if request.phoneHotspotTimedSetup {
                        if request.fxTiming == nil {
                            request.fxTiming = NiuHotspotChallengeTiming(credentialCompletedAt: now)
                        }
                        if transportConfirmed {
                            schedulePhoneHotspotNoAckSettleCheck(
                                request, after: NiuHotspotCredentialSettlePolicy.noAckSettleDelay)
                        }
                        serviceFXPro2025Timing(request)
                        return
                    }
                    if !request.pendingSecondaryChallenges.isEmpty {
                        let challenge = request.pendingSecondaryChallenges.removeFirst()
                        respondToSecondaryChallenge(request, challenge)
                    }
                    finishNetworkIfReady(request)
                    return
                }
                guard request.secondaryChallengeWriteInFlight else {
                    if request.phoneHotspotTimedSetup {
                        serviceFXPro2025Timing(request)
                    } else {
                        finishNetworkIfReady(request)
                    }
                    return
                }
                request.secondaryChallengeWriteInFlight = false
                request.secondaryChallengeHandled = false
                if !request.op.isQuery {
                    appendDiagnosticLog(.photoStage("FX 配网：二次挑战回应写入完成"))
                }
                if request.timedOutDuringChallengeWrite {
                    request.timedOutDuringChallengeWrite = false
                    if !request.op.isQuery {
                        appendDiagnosticLog(.photoStage("FX 配网：二次挑战回应写入超时，已中止且未重试"))
                    }
                    finishNetwork(nil)
                    return
                }
                if request.hasDeferredFinish {
                    let deferred = request.deferredFinishResult
                    request.hasDeferredFinish = false
                    request.deferredFinishResult = nil
                    finishNetwork(deferred)
                    return
                }
                if request.phoneHotspotTimedSetup {
                    serviceFXPro2025Timing(request)
                    return
                }
                if !request.pendingSecondaryChallenges.isEmpty {
                    let challenge = request.pendingSecondaryChallenges.removeFirst()
                    respondToSecondaryChallenge(request, challenge)
                    return
                }
                finishNetworkIfReady(request)
                return
            }
            request.written = true
            if let reply = request.reply { finishNetwork(reply) }
            return
        }
        if pendingNetwork == nil, pendingFXChallengeWrite, characteristic === transmitCharacteristic,
           connectedPeripheral === peripheral, notificationEpoch == connectionEpoch {
            pendingFXChallengeWrite = false
            networkWriteInFlight = false
            if let error {
                appendDiagnosticLog(.photoStage("手机热点兼容：独立二次挑战回应写入失败（错误码 \((error as NSError).code)），已中止后续回应"))
                pendingStandaloneFXChallenges.removeAll()
                return
            }
            guard !pendingStandaloneFXChallenges.isEmpty else { return }
            let next = pendingStandaloneFXChallenges.removeFirst()
            guard abandonedWriteCallbacks == 0,
                  let owner = liveHotspot?.link as? NiuPhoneHotspot20,
                  owner.phoneHotspotCompatibilityAttemptStillSelected,
                  !owner.phoneHotspotObservationInvalidated,
                  owner.writeAuthorizationValid, owner.navigationIdle,
                  liveSessionBindingMatches(),
                  !owner.hasAnsweredFXChallenge(next), !owner.fxChallengeLimitReached,
                  let peer = connectedPeripheral, peer.state == .connected,
                  let tx = transmitCharacteristic,
                  let reply = owner.takeFXSecondaryChallengeReply(next) else {
                pendingStandaloneFXChallenges.removeAll()
                return
            }
            let plan: NetworkWritePlan
            switch networkWritePlan(for: tx, peer: peer, frameCount: reply.count) {
            case .success(let selected):
                plan = selected
            case .failure(let failure):
                if isPhoneHotspotCompatibilityProvisioning {
                    logFXProWriteFailure("手机热点兼容：排队二次挑战回应写入前校验失败", failure)
                }
                pendingStandaloneFXChallenges.removeAll()
                return
            }
            pendingFXChallengeWrite = true
            networkWriteInFlight = true
            peer.writeNiuPacket(reply, for: tx, type: plan.type)
            if plan.mode == .withoutResponse {
                handleTransportWriteCompletion(peer, characteristic: tx, error: nil,
                                               transportConfirmed: false)
            }
            return
        }
        if instructionPending != nil, characteristic === transmitCharacteristic {
            if let error {
                finishInstruction(.failed(error.localizedDescription))
            }
            return
        }
        if kqiAuth != nil, characteristic === transmitCharacteristic {
            if let error {
                finishKqiAuth(.failed(error.localizedDescription), failureOutcome: .abnormal)
            }
            return
        }
        guard !isDisposed,
              connectedPeripheral === peripheral,
              notificationPhase == .listening,
              let channel = navigationChannel,
              channel.epoch == connectionEpoch,
              channel.characteristic === characteristic else { return }
        channel.didWriteValue(for: characteristic, error: error)
    }

    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        precondition(Thread.isMainThread)
        guard !isDisposed,
              connectedPeripheral === peripheral,
              connectionEpoch == notificationEpoch,
              notificationPhase == .listening,
              let channel = navigationChannel,
              channel.epoch == connectionEpoch else { return }
        channel.peripheralIsReady()
    }

    func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        guard !isDisposed, connectedPeripheral === peripheral else { return }
        let notifyService = notifyCharacteristic?.service
        let transmitService = transmitCharacteristic?.service
        let ticketService = fxProTicketCharacteristic?.service
        let invalidatesRoles = invalidatedServices.contains { service in
            if let notifyService, service === notifyService { return true }
            if let transmitService, service === transmitService { return true }
            if let ticketService, service === ticketService { return true }
            return false
        }
        guard let match = niuMatch else { return }
        guard invalidatesRoles || invalidatedServices.contains(where: {
            $0.uuid.uuidString.lowercased() == match.serviceUUID.lowercased()
        }) else { return }
        if presentationMode == .networkProvisioning {
            failProvisioning(CWL("小牛 GATT 服务已变化，未发送配网信息。"), reason: .sessionChanged)
        }
        setStatus(CWL("小牛 GATT 服务已变化，已停止通知并断开连接。"))
        resetNotificationState(disable: true)
        central?.cancelPeripheralConnection(peripheral)
        finishConnectionState(reason: 5)
    }

    private func updateRadioDetails(for peripheral: CBPeripheral) {
        let withResponse = peripheral.maximumWriteValueLength(for: .withResponse)
        let withoutResponse = peripheral.maximumWriteValueLength(for: .withoutResponse)
        let withResponseText = withResponse > 0 ? "\(withResponse)" : CWL("未知")
        let withoutResponseText = withoutResponse > 0 ? "\(withoutResponse)" : CWL("未知")
        let transmitText: String
        if let roles = roleResolution.roles {
            if roles.transmitSupportsWrite {
                transmitText = CWL("TX 支持有响应写入")
            } else if roles.transmitSupportsWriteWithoutResponse {
                transmitText = CWL("TX 仅支持无响应写入（本页不使用）")
            } else {
                transmitText = CWL("TX 无写入属性")
            }
        } else if case .unavailable(let failure) = roleResolution {
            transmitText = CWL("TX 不可用：{1}", [String(describing: (failure.guidance))])
        } else {
            transmitText = CWL("TX 未确认")
        }
        radioDetailsLabel.text = CWL("系统报告有响应写入观察上限 {1} 字节（不是 MTU）；无响应写入 {2} 字节。{3}。仅显示，不写入。", [String(describing: (withResponseText)), String(describing: (withoutResponseText)), String(describing: (transmitText))])
        appendDiagnosticLog(.limits(withResponse: withResponse, withoutResponse: withoutResponse))
    }

    private func propertyText(_ properties: CBCharacteristicProperties) -> String {
        var parts: [String] = []
        if properties.contains(.read) { parts.append(CWL("读")) }
        if properties.contains(.write) { parts.append(CWL("写")) }
        if properties.contains(.writeWithoutResponse) { parts.append(CWL("无响应写")) }
        if properties.contains(.notify) { parts.append(CWL("通知")) }
        if properties.contains(.indicate) { parts.append(CWL("指示")) }
        return parts.isEmpty ? CWL("无可枚举属性") : parts.joined(separator: " / ")
    }

    private func displayName(_ peripheral: CBPeripheral) -> String {
        peripheral.name ?? discoveredNames[peripheral.identifier] ?? CWL("未命名设备")
    }

    private func suspendForBackground() {
        guard !isDisposed else { return }
        if dashboardRepair {
            (presentedViewController as? UIAlertController)?.dismiss(animated: false)
            finishDashboardRepair(CWL("已离开前台，修复会话已结束。请查看仪表状态，未自动重试。"))
            return
        }
        stopScan()
        let streaming = retainingDashboardSession?() == true && networkProvisioningSessionCurrent
        let pendingSetup = liveReconnectActive || phoneHotspotRecovery.isRecovering ||
            provisioningGate?.isAwaitingConnection == true || liveSessionController.state.isPending ||
            (!streaming && (pendingNetwork != nil || networkWriteInFlight)) || pendingFXChallengeWrite ||
            kqiAuth != nil || instructionPending != nil || directStartupProbeToken != nil
        let action = NiuBluetoothBackgroundAction.resolve(
            connected: connectedPeripheral?.state == .connected,
            pendingSetup: pendingSetup,
            authorized: networkProvisioningSessionCurrent,
            continuousProjection: presentationMode == .projectionExperiment && livePhotoID != nil &&
                !singleFrame && canContinueProjectionInBackground?() == true)
        if action != .cancelPending {
            // Retain the peripheral, its notification binding and the existing
            // vehicle grant. The dashboard AP can disappear if BLE is released.
            if notificationTestPhase != .idle {
                finishNotificationTest(.cancelled, packets: notificationTestObservedPackets,
                                       bytes: notificationTestObservedBytes,
                                       detail: CWL("应用进入后台，已停止通知测试。"))
            }
            cancelSampleWriteTest(detail: CWL("应用进入后台，已停止写入测试。"))
            if action == .keepConnection {
                photoAutoStart.cancel()
                if livePhotoID != nil || imagePreparationID != nil || authorizedIntegration.isTransferActive {
                    stopImageTransfer()
                }
            }
            recordConnection(action == .continueProjection
                ? "应用进入后台，保留蓝牙连接并继续投屏"
                : "应用进入后台，保留已有蓝牙连接和通知状态")
            return
        }
        cancelPhoneHotspotPollingRecovery(CWL("应用进入后台，已停止蓝牙自动重连。"))
        if presentationMode == .networkProvisioning, let gate = provisioningGate, gate.isActive {
            gate.cancel()
            reportProvisioningState(.cancelled)
        }
        if livePhotoID != nil || imagePreparationID != nil { stopImageTransfer() }
        cancelLiveReconnect(cleanupConnection: true)
        resetNotificationState(disable: true)
        kqiNavigationHandoff.invalidate()
        if let peripheral = connectedPeripheral ?? connectingPeripheral {
            central?.cancelPeripheralConnection(peripheral)
        }
        finishConnectionState(reason: 3)
        setScanButtonTitle(CWL("重新扫描附近蓝牙设备"))
        setStatus(CWL("应用进入后台，扫描与连接已停止并清理。回到前台可重新扫描。"))
    }

    // MARK: - Wi-Fi provisioning auto authorization

    private func provisioningCredentialLabel(for peer: UUID) -> String {
        guard let credentials = NiuKqiCredentialVault.shared.current(for: peer) else { return "" }
        return credentials.vehicleLabel ?? credentials.bleName ?? credentials.maskedMac
    }

    private func provisioningEnvironmentIsCurrent() -> Bool {
        provisioningEnvironmentCurrent?() ?? false
    }

    private func reportProvisioningState(_ state: NiuProvisioningHelpState) {
        guard presentationMode == .networkProvisioning else { return }
        setStatus(state.message)
        onProvisioningState?(state)
    }

    private func failProvisioning(_ message: String, reason: NiuProvisioningBlockReason = .failed) {
        guard presentationMode == .networkProvisioning, let gate = provisioningGate, gate.isActive else { return }
        gate.fail(message, reason: reason)
        reportProvisioningState(gate.state)
    }

    private func abortProvisioning(reason: String, blockReason: NiuProvisioningBlockReason = .failed) {
        guard presentationMode == .networkProvisioning, let gate = provisioningGate, gate.isActive else { return }
        gate.fail(reason, reason: blockReason)
        reportProvisioningState(gate.state)
        stopScan()
        if let peripheral = connectedPeripheral ?? connectingPeripheral {
            central?.cancelPeripheralConnection(peripheral)
        }
        finishConnectionState(reason: 2)
    }

    private func reportProvisioningSessionState() {
        guard presentationMode == .networkProvisioning, let gate = provisioningGate else { return }
        switch liveSessionController.state {
        case .authorized:
            guard !provisioningAuthorizedNotified, liveSessionBindingMatches(),
                  let peer = connectedPeripheral?.identifier else { return }
            let activeCredential = NiuKqiCredentialVault.shared.current(for: peer)
            let verifiedFXProTicket = gate.mode == .phoneHotspot
                && (activeCredential.map {
                    self.fxProTicketVerifiedForCurrentSession(peer: peer, credentials: $0)
                } ?? false)
            let summary = NiuKqiCredentialVault.shared.projectionSummary()
            let flags = summary?.flags ?? [:]
            let sessionProtocol = niuMatch?.protocolVersion ?? inferredProtocolVersion ?? 0
            let credentialProtocol = summary?.protocolVersion ?? 0
            let model = NiuModelStore.load()
            guard liveSessionController.capabilities.contains(.projectionStatus),
                  liveHotspot != nil else {
                let capabilityReason = NiuProvisioningCapabilityPolicy.failureReason(
                    mode: gate.mode, flags: flags,
                    sessionProtocolVersion: sessionProtocol,
                    credentialProtocolVersion: credentialProtocol,
                    verifiedFXProTicket: verifiedFXProTicket,
                    model: model) ?? .projectionStatusUnavailable
                let capabilityDetail = capabilityReason == .projectionStatusUnavailable
                    ? CWL("会话未提供 Wi-Fi 投屏状态来源") : CWL("能力/标记/协议未满足")
                appendDiagnosticLog(.photoStage(
                    "车辆配网授权后能力检查未通过（\(capabilityReason.logLabel)）：\(capabilityDetail)"))
                gate.fail(capabilityReason.message, reason: capabilityReason)
                reportProvisioningState(gate.state)
                return
            }
            let label = provisioningCredentialLabel(for: peer)
            let env = provisioningEnvironmentIsCurrent()
            let capabilitySupported = NiuProvisioningCapabilityPolicy.modeSupported(
                mode: gate.mode, flags: flags,
                sessionProtocolVersion: sessionProtocol,
                credentialProtocolVersion: credentialProtocol,
                verifiedFXProTicket: verifiedFXProTicket,
                model: model)
            let capabilityFailureReason = NiuProvisioningCapabilityPolicy.failureReason(
                mode: gate.mode, flags: flags,
                sessionProtocolVersion: sessionProtocol,
                credentialProtocolVersion: credentialProtocol,
                verifiedFXProTicket: verifiedFXProTicket,
                model: model) ?? .capabilityUnknown
            guard gate.authorizationSucceeded(
                credentialLabel: label,
                selectedPresetDigest: NiuBLEPreset.selected?.digest,
                accountVehicle: NiuKqiCredentialVault.shared.selectedVehicle() ?? "",
                environmentCurrent: env,
                currentBoundPeerDigest: NiuKqiCredentialVault.shared.boundPeerDigest(),
                requireVerifiedBinding: true,
                capabilitySupported: capabilitySupported,
                capabilityFailureReason: capabilityFailureReason
            ) else {
                if !capabilitySupported {
                    appendDiagnosticLog(.photoStage(
                        "车辆配网能力核验未通过（\(capabilityFailureReason.logLabel)）"))
                }
                reportProvisioningState(gate.state)
                return
            }
            provisioningAuthorizedNotified = true
            reportProvisioningState(.ready)
            onProvisioningAuthorized?()
        case .denied, .exhausted, .unavailable, .sdkMissing, .notReady:
            guard gate.isActive else { return }
            gate.fail(liveSessionStatusText(liveSessionController.state), reason: .notAuthorized)
            reportProvisioningState(gate.state)
        default:
            break
        }
    }

    private func disposeBluetooth() {
        clearWheelPairingAttempt()
        cancelPhoneHotspotPollingRecovery(CWL("蓝牙页面已关闭，已取消自动重连。"))
        cancelDirectStartupProbe(CWL("蓝牙页面已关闭，本次预检已中止；请重新点击启动。"))
        if presentationMode == .networkProvisioning {
            if let gate = provisioningGate, gate.isActive {
                gate.cancel()
                onProvisioningState?(.cancelled)
            }
            provisioningGate = nil
            provisioningEnvironmentCurrent = nil
            onProvisioningAuthorized = nil
        }
        guard !isDisposed else { return }
        stopBLENavigationPromptTimer()
        invalidatePhotoContinuity()
        invalidateHotspotContinuity()
        liveStats.reset()
        liveTransferStartedAt = 0
        cancelVersionMismatchPrompt()
        let wasConnected = connectedPeripheral != nil || connectingPeripheral != nil
        if livePhotoID != nil || imagePreparationID != nil { stopImageTransfer() }
        authorizedIntegration.endCompatibilitySession(reason: CWL("蓝牙页面已关闭"))
        liveCompatibilityModel = nil
        cancelLiveReconnect(cleanupConnection: true)
        isDisposed = true
        connectionEpoch += 1
        scanWorkItem?.cancel(); scanWorkItem = nil
        connectWorkItem?.cancel(); connectWorkItem = nil
        discoveryWorkItem?.cancel(); discoveryWorkItem = nil
        characteristicWorkItem?.cancel(); characteristicWorkItem = nil
        resetFXProDiscoveryState()
        if isScanning {
            central?.stopScan()
            appendDiagnosticLog(.photoStage("蓝牙扫描已停止"))
        }
        isScanning = false
        resetNotificationState(disable: true)
        liveSessionTickWorkItem?.cancel()
        liveSessionTickWorkItem = nil
        liveSessionController.dispose()
        kqiNavigationHandoff.invalidate()
        liveAttachedNavigationSource = nil
        liveNavigationAttachSkipped = false
        liveOwnedProjectionSource = nil
        liveValidatedAddress = nil
        lastAppliedLiveSessionState = .cancelled
        invalidateNavigationTransport()
        navigationProvider = nil
        authorizedIntegration.setBusinessSessionBound(false)
        onWheelDirection = nil
        clearPageProjectionSourceIfOwned()
        imageTransferTimer?.cancel()
        imageTransferTimer = nil
        imageTransferGeneration += 1
        if authorizedIntegration.isTransferActive { authorizedIntegration.stop() }
        if sampleWriteSender != nil {
            cancelSampleWriteTest(detail: CWL("页面已关闭，已停止后续写入。"))
        }
        sampleWriteTimer?.cancel()
        sampleWriteTimer = nil
        if let peripheral = connectedPeripheral ?? connectingPeripheral {
            peripheral.delegate = nil
            central?.cancelPeripheralConnection(peripheral)
        }
        central?.delegate = nil
        central = nil
        connectingPeripheral = nil
        connectedPeripheral = nil
        selectedService = nil
        characteristics.removeAll()
        controllerPhase = .disconnected
        connectedDeviceHash = nil
        clearNIUDetection()
        pendingScanRequest = false
        if wasConnected { recordConnection("已关闭页面，断开蓝牙连接") }
        updateWheelCaptureLiveStatus()
        onProjectionChange?()
    }

    // MARK: - Offline navigation JPEG preview

    private func buildOfflinePreview() {
        previewStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        previewGeneration += 1
        isLoopbackRunning = false
        previewFirstJPEGData = nil
        loopbackButton.isEnabled = true
        loopbackStatusLabel.text = CWL("依次检查正常传输、丢 1 片和丢 2 片后的图片重组。不会连接车辆。")
        let current = settings
        guard let sample = sampleNavigationImage(width: current.jpegWidth, height: current.jpegHeight) else {
            previewStack.addArrangedSubview(makePlaceholder(CWL("无法生成示例导航图。")))
            return
        }

        let resolution = previewProtocolResolution()
        let versionText = resolution.label
        let budget = current.protocolMTUBudget(protocolVersion: resolution.version)
        let effectivePayload = current.payloadLimit > 0
            ? min(current.payloadLimit, budget)
            : budget
        let payloadText = current.payloadLimit > 0
            ? CWL("手动上限 {1}，有效 {2}", [String(describing: (current.payloadLimit)), String(describing: (effectivePayload))])
            : CWL("自动 {1}", [String(describing: (effectivePayload))])

        var isFirst = true
        for (caption, quality) in [(CWL("首帧"), current.firstJPEGQuality), (CWL("后续"), current.subsequentJPEGQuality)] {
            guard let data = sample.jpegData(compressionQuality: CGFloat(quality) / 100),
                  let image = UIImage(data: data) else {
                previewStack.addArrangedSubview(makePlaceholder(CWL("{1} JPEG 生成失败。", [String(describing: (caption))])))
                continue
            }
            if isFirst {
                previewFirstJPEGData = data
                isFirst = false
            }
            let estimate = current.previewEstimate(byteCount: data.count,
                                                   protocolVersion: resolution.version)
            let container = UIStackView()
            container.axis = .vertical
            container.spacing = 4

            let imageView = UIImageView(image: image)
            imageView.contentMode = .scaleAspectFit
            imageView.backgroundColor = .black
            imageView.layer.cornerRadius = 6
            imageView.clipsToBounds = true
            imageView.heightAnchor.constraint(equalToConstant: 150).isActive = true

            let skip = estimate.isSkipped
                ? CWL(" · 小于最小长度 {1} 字节，按规则跳过", [String(describing: (current.minimumImageLength))])
                : ""
            let label = makePlaceholder(CWL("{1} · {2}×{3} · JPEG 质量 {4}% · {5} 字节{6}\n元数据 {7} 字节（{8}×{9}，{10} 字节）· 有效载荷 {11} 字节 · 分片约 {12} 片 · ACK 每 {13} 片一组（约 {14} 组）", [String(describing: (caption)), String(describing: (current.jpegWidth)), String(describing: (current.jpegHeight)), String(describing: (quality)), String(describing: (data.count)), String(describing: (skip)), String(describing: (estimate.metadataByteCount)), String(describing: (current.jpegWidth)), String(describing: (current.jpegHeight)), String(describing: (data.count)), String(describing: (estimate.payloadBudget)), String(describing: (estimate.chunkCount)), String(describing: (current.ackGroupSize)), String(describing: (estimate.ackGroupCount))]))
            container.addArrangedSubview(imageView)
            container.addArrangedSubview(label)
            previewStack.addArrangedSubview(container)
        }

        let summary = makePlaceholder(CWL("协议：{1} · MTU {2} 字节（估算）· 有效载荷：{3} 字节 · 每组确认 {4} 片。\n间隔估算：慢速 <30 km/h {5} ms；快速 ≥30 km/h {6} ms；忙时超时 {7} ms。未读取 GPS 或车速，仅本地估算。", [String(describing: (versionText)), String(describing: (current.mtu)), String(describing: (payloadText)), String(describing: (current.ackGroupSize)), String(describing: (current.slowRefreshMilliseconds)), String(describing: (current.fastRefreshMilliseconds)), String(describing: (current.busyTimeoutMilliseconds))]))
        previewStack.addArrangedSubview(summary)

        let note = makePlaceholder(CWL("以上为本地 JPEG 预览与传输估算，未发送任何蓝牙数据。手动协议、MTU、载荷或确认设置不会改变实际无线电 MTU 或车辆协议版本，也不写入任何蓝牙特征。"))
        previewStack.addArrangedSubview(note)
        previewStack.addArrangedSubview(loopbackButton)
        previewStack.addArrangedSubview(loopbackStatusLabel)
    }

    private func runLocalLoopback() {
        guard !isLoopbackRunning else { return }
        guard let data = previewFirstJPEGData else {
            loopbackStatusLabel.text = CWL("文件传输 · 仅本地回环：没有可用的首帧 JPEG。")
            return
        }
        let current = settings
        if data.count < current.minimumImageLength {
            loopbackStatusLabel.text = CWL("文件传输 · 仅本地回环：已跳过，JPEG {1} 字节小于最小长度 {2} 字节。", [String(describing: (data.count)), String(describing: (current.minimumImageLength))])
            return
        }
        let generation = previewGeneration
        let resolution = previewProtocolResolution()
        let version = resolution.version
        isLoopbackRunning = true
        loopbackButton.isEnabled = false
        loopbackStatusLabel.text = CWL("正在测试单张 JPEG 的分片与重组…")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var lines = [String]()
            var passed = 0
            var pieces = 0
            for losses in 0...2 {
                let result = NiuBLEProjectionLoopback.run(
                    fileData: data, width: UInt16(current.jpegWidth), height: UInt16(current.jpegHeight),
                    mtu: current.mtu, protocolVersion: version, minimumFileBytes: current.minimumImageLength,
                    payloadLimit: current.payloadLimit > 0 ? current.payloadLimit : nil,
                    chunkGroupSize: current.ackGroupSize,
                    busyTimeout: TimeInterval(current.busyTimeoutMilliseconds) / 1000,
                    simulateDropAt: losses == 0 ? nil : 0, dropSecondChunk: losses == 2
                )
                let label = losses == 0 ? CWL("无丢片") : CWL("模拟丢 {1} 片", [String(describing: (losses))])
                guard result.completed && result.integrityVerified else {
                    let reason = result.error.map { String(describing: $0) } ?? CWL("重组不一致")
                    lines.append(label + CWL(" · 失败（{1}）", [String(describing: (reason))]))
                    break
                }
                pieces = Int(result.chunkCount)
                if pieces < losses {
                    lines.append(label + CWL(" · 跳过（分片数不足）"))
                } else if Int(result.retransmissionCount) != losses {
                    lines.append(label + CWL(" · 失败（重传次数异常）"))
                } else {
                    passed += 1
                    lines.append(label + CWL(" · 通过 · {1} 片 · ACK {2} 组 · 补 {3} 片", [String(describing: (pieces)), String(describing: (result.ackGroupCount)), String(describing: (losses))]))
                }
            }
            let report = CWL("单图离线测试 · JPEG {1} 字节 · 未发送到车辆", [String(describing: (data.count))]) + "\n" + lines.joined(separator: "\n")
            DispatchQueue.main.async { [weak self, pieces, passed] in
                guard let self, self.previewGeneration == generation else { return }
                self.isLoopbackRunning = false
                self.loopbackButton.isEnabled = true
                self.loopbackStatusLabel.text = report
                self.appendDiagnosticLog(.test(kind: .navigationImage, state: passed == 3 ? .succeeded : .failed,
                                               packets: pieces, bytes: data.count))
            }
        }
    }



    private func sampleNavigationImage(width: Int, height: Int) -> UIImage? {
        guard width > 0, height > 0 else { return nil }
        let size = CGSize(width: width, height: height)
        let base = CGSize(width: 345, height: 255)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            context.cgContext.saveGState()
            context.cgContext.scaleBy(x: size.width / base.width, y: size.height / base.height)

            let background = UIColor(red: 0.04, green: 0.07, blue: 0.10, alpha: 1)
            background.setFill()
            context.cgContext.fill(CGRect(origin: .zero, size: base))

            let route = UIBezierPath()
            route.move(to: CGPoint(x: 38, y: 214))
            route.addCurve(to: CGPoint(x: 188, y: 150),
                           controlPoint1: CGPoint(x: 74, y: 172),
                           controlPoint2: CGPoint(x: 150, y: 190))
            route.addCurve(to: CGPoint(x: 304, y: 86),
                           controlPoint1: CGPoint(x: 232, y: 110),
                           controlPoint2: CGPoint(x: 262, y: 118))
            UIColor(red: 0.10, green: 0.78, blue: 0.86, alpha: 1).setStroke()
            route.lineWidth = 12
            route.lineCapStyle = .round
            route.lineJoinStyle = .round
            route.stroke()

            let arrow = UIBezierPath()
            arrow.move(to: CGPoint(x: 304, y: 54))
            arrow.addLine(to: CGPoint(x: 330, y: 100))
            arrow.addLine(to: CGPoint(x: 286, y: 100))
            arrow.close()
            UIColor.white.setFill()
            arrow.fill()

            let title = CWL("导航示例")
            (title as NSString).draw(at: CGPoint(x: 22, y: 20), withAttributes: [
                .font: UIFont.boldSystemFont(ofSize: 24),
                .foregroundColor: UIColor.white
            ])
            let detail = CWL("{1}×{2} · 本地生成", [String(describing: (width)), String(describing: (height))])
            (detail as NSString).draw(at: CGPoint(x: 22, y: 52), withAttributes: [
                .font: UIFont.systemFont(ofSize: 13),
                .foregroundColor: UIColor(white: 0.78, alpha: 1)
            ])
            let distance = CWL("左转 300 m")
            (distance as NSString).draw(at: CGPoint(x: 22, y: 112), withAttributes: [
                .font: UIFont.boldSystemFont(ofSize: 20),
                .foregroundColor: UIColor.white
            ])
            context.cgContext.restoreGState()
        }
    }
}

extension NiuBluetoothViewController: PHPickerViewControllerDelegate {
    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        guard let provider = results.first?.itemProvider,
              provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) else {
            picker.dismiss(animated: true)
            return
        }
        picker.dismiss(animated: true) { [weak self] in
            provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                guard let self else { return }
                guard let data else {
                    DispatchQueue.main.async {
                        self.imageStatusLabel.text = CWL("无法读取所选图片，请换一张再试。")
                    }
                    return
                }
                DispatchQueue.main.async {
                    self.preparePickedImage(data)
                }
            }
        }
    }
}

// MARK: - Continuous navigation image page

private let niuContinuousNavigationCIContext = CIContext(options: [.cacheIntermediates: false])

/// Dedicated, scrollable local test page for repeated JPEG preparation and the
/// existing in-memory loopback. It never writes a radio, captures other apps,
/// persists images or grants vehicle readiness.
final class NiuContinuousNavigationTestViewController: UIViewController {
    var profile = NiuAdaptiveNavigationImageProfile.load()
    var mtuSize = 185
    var protocolVersion = 21
    var expectedGeneration = 0
    var localCapability: NiuLocalCapability = .unknown
    var currentProjectionFrameProvider: (() -> CVPixelBuffer?)?
    var currentProjectionAvailabilityNote: String?
    var navigationCapabilityProvider: (() -> NiuNavigationCapabilitySnapshot?)?
    var requestRateSync: ((Int, Int) -> Void)?
    var onDiagnosticEvent: ((NiuBLEDiagnosticLog.Event) -> Void)?

    private enum Payload {
        case image(UIImage)
        case pixelBuffer(CVPixelBuffer)
    }

    private let scrollView = UIScrollView()
    private let stack = UIStackView()
    private let sourceControl = UISegmentedControl(items: NiuNavigationImageSource.allCases.map { CWL($0.title) })
    private let cadenceControl = UISegmentedControl(items: NiuNavigationFrameCadence.allCases.map { CWL($0.title) })
    private let previewView = UIImageView()
    private let capabilityLabel = UILabel()
    private let authorizationLabel = UILabel()
    private let sourceNoteLabel = UILabel()
    private let statusLabel = UILabel()
    private let metricsLabel = UILabel()
    private let startButton = UIButton(type: .system)
    private let stopButton = UIButton(type: .system)
    private let resetButton = UIButton(type: .system)
    private let syncScenarioControl = UISegmentedControl(items: NiuNavigationLocalScenario.allCases.map { CWL($0.title) })
    private let syncButton = UIButton(type: .system)
    private let syncLabel = UILabel()
    private let realSyncButton = UIButton(type: .system)
    private let realSyncLabel = UILabel()

    private let coordinator = NiuNavigationSyncCoordinator()
    private var engine = NiuNavigationFrameStreamEngine()
    private var payloads: [Int: Payload] = [:]
    private var frameID = 0
    private var consecutiveMisses = 0
    private var didLogFailure = false
    private var timer: Timer?
    private var syncTimer: Timer?
    private var rateSyncTimer: Timer?
    private var syncSimulation = NiuNavigationLocalSyncSimulation()
    private var backgroundObserver: NSObjectProtocol?
    private var hasAppeared = false

    deinit {
        timer?.invalidate()
        syncTimer?.invalidate()
        rateSyncTimer?.invalidate()
        if let backgroundObserver {
            NotificationCenter.default.removeObserver(backgroundObserver)
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        title = CWL("连续导航图片")
        buildUI()
        backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.enterBackground()
        }
        refresh()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        hasAppeared = true
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        guard hasAppeared else { return }
        hasAppeared = false
        previewView.image = nil
        cancelSyncWork()
        stop(reason: nil)
    }

    private func buildUI() {
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scrollView)
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])

        stack.axis = .vertical
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor, constant: 16),
            stack.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor, constant: -24),
            stack.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor, constant: -16),
            stack.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor, constant: -32)
        ])

        let warning = makeLabel(CWL("本地模式：只在内存中重复准备 JPEG 并走本机回环；不写蓝牙、不写入车辆，也不代表车辆 ACK。"))
        warning.textColor = .systemRed
        warning.font = .preferredFont(forTextStyle: .subheadline)

        capabilityLabel.font = .preferredFont(forTextStyle: .footnote)
        capabilityLabel.textColor = .secondaryLabel
        capabilityLabel.numberOfLines = 0
        authorizationLabel.font = .preferredFont(forTextStyle: .footnote)
        authorizationLabel.textColor = .systemOrange
        authorizationLabel.numberOfLines = 0

        sourceControl.selectedSegmentIndex = 0
        sourceControl.addAction(UIAction { [weak self] _ in self?.sourceChanged() }, for: .valueChanged)
        cadenceControl.selectedSegmentIndex = 1
        cadenceControl.addAction(UIAction { [weak self] _ in
            guard let self, self.engine.isRunning else { return }
            self.scheduleTimer()
        }, for: .valueChanged)

        sourceNoteLabel.font = .preferredFont(forTextStyle: .footnote)
        sourceNoteLabel.textColor = .secondaryLabel
        sourceNoteLabel.numberOfLines = 0

        previewView.contentMode = .scaleAspectFit
        previewView.backgroundColor = .black
        previewView.layer.cornerRadius = 6
        previewView.clipsToBounds = true
        previewView.heightAnchor.constraint(equalToConstant: 170).isActive = true

        for (button, title) in [(startButton, CWL("开始连续本地测试")),
                                (stopButton, CWL("停止")),
                                (resetButton, CWL("重置统计（停止后）"))] {
            button.setTitle(title, for: .normal)
            button.titleLabel?.font = .preferredFont(forTextStyle: .body)
            button.titleLabel?.numberOfLines = 0
            button.layer.borderColor = UIColor.systemBlue.cgColor
            button.layer.borderWidth = 1
            button.layer.cornerRadius = 8
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        }
        stopButton.setTitleColor(.systemRed, for: .normal)
        stopButton.layer.borderColor = UIColor.systemRed.cgColor
        startButton.addAction(UIAction { [weak self] _ in self?.startStream() }, for: .touchUpInside)
        stopButton.addAction(UIAction { [weak self] _ in self?.stop(reason: nil) }, for: .touchUpInside)
        resetButton.addAction(UIAction { [weak self] _ in self?.resetMetrics() }, for: .touchUpInside)

        statusLabel.font = .preferredFont(forTextStyle: .footnote)
        statusLabel.textColor = .secondaryLabel
        statusLabel.numberOfLines = 0
        metricsLabel.font = .preferredFont(forTextStyle: .footnote)
        metricsLabel.textColor = .label
        metricsLabel.numberOfLines = 0

        syncScenarioControl.selectedSegmentIndex = 0
        syncButton.setTitle(CWL("本地演练速率同步（不发命令）"), for: .normal)
        syncButton.titleLabel?.font = .preferredFont(forTextStyle: .body)
        syncButton.titleLabel?.numberOfLines = 0
        syncButton.layer.borderColor = UIColor.systemBlue.cgColor
        syncButton.layer.borderWidth = 1
        syncButton.layer.cornerRadius = 8
        syncButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        syncButton.addAction(UIAction { [weak self] _ in self?.startSyncSimulation() }, for: .touchUpInside)
        syncLabel.font = .preferredFont(forTextStyle: .footnote)
        syncLabel.textColor = .secondaryLabel
        syncLabel.numberOfLines = 0

        realSyncButton.setTitle(CWL("请求真实速率同步（已授权适配器）"), for: .normal)
        realSyncButton.titleLabel?.font = .preferredFont(forTextStyle: .body)
        realSyncButton.titleLabel?.numberOfLines = 0
        realSyncButton.layer.borderColor = UIColor.systemBlue.cgColor
        realSyncButton.layer.borderWidth = 1
        realSyncButton.layer.cornerRadius = 8
        realSyncButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        realSyncButton.addAction(UIAction { [weak self] _ in self?.requestRealRateSync() },
                                 for: .touchUpInside)
        realSyncLabel.font = .preferredFont(forTextStyle: .footnote)
        realSyncLabel.textColor = .secondaryLabel
        realSyncLabel.numberOfLines = 0

        stack.addArrangedSubview(warning)
        stack.addArrangedSubview(section(CWL("本机与真实通道"), views: [capabilityLabel, authorizationLabel]))
        stack.addArrangedSubview(section(CWL("画面来源"), views: [sourceControl, sourceNoteLabel]))
        stack.addArrangedSubview(section(CWL("当前 JPEG 预览"), views: [previewView]))
        stack.addArrangedSubview(section(CWL("节奏与统计"), views: [cadenceControl, metricsLabel]))
        stack.addArrangedSubview(section(CWL("控制"), views: [startButton, stopButton, resetButton, statusLabel]))
        stack.addArrangedSubview(section(CWL("真实速率同步（仅已授权适配器）"),
                                        views: [realSyncLabel, realSyncButton]))
        stack.addArrangedSubview(section(CWL("授权与速率同步演练（仅本地）"),
                                        views: [syncScenarioControl, syncButton, syncLabel]))
        updateSourceNote()
    }

    private func section(_ title: String, views: [UIView]) -> UIStackView {
        let titleLabel = UILabel()
        titleLabel.text = title
        titleLabel.font = .preferredFont(forTextStyle: .headline)
        titleLabel.numberOfLines = 0
        let body = UIStackView(arrangedSubviews: views)
        body.axis = .vertical
        body.spacing = 8
        let section = UIStackView(arrangedSubviews: [titleLabel, body])
        section.axis = .vertical
        section.spacing = 8
        return section
    }

    private func makeLabel(_ text: String) -> UILabel {
        let label = UILabel()
        label.text = text
        label.numberOfLines = 0
        return label
    }

    private var selectedSource: NiuNavigationImageSource {
        let index = sourceControl.selectedSegmentIndex
        let sources = NiuNavigationImageSource.allCases
        return sources[max(0, min(index, sources.count - 1))]
    }

    private var selectedCadence: NiuNavigationFrameCadence {
        let index = cadenceControl.selectedSegmentIndex
        let cadences = NiuNavigationFrameCadence.allCases
        return cadences[max(0, min(index, cadences.count - 1))]
    }

    private func sourceChanged() {
        if engine.isRunning {
            stop(reason: CWL("已切换来源，连续测试已停止。"))
        }
        previewView.image = nil
        updateSourceNote()
        refresh()
    }

    private func updateSourceNote() {
        switch selectedSource {
        case .sample:
            sourceNoteLabel.text = CWL("动态样图：每帧重新绘制移动标记与时间戳，JPEG 字节不会复用。")
        case .currentProjection:
            if currentProjectionFrameProvider == nil {
                sourceNoteLabel.text = currentProjectionAvailabilityNote
                    ?? CWL("当前投屏画面不可用：未在投屏、未显示视频，或系统不支持读取。")
            } else {
                sourceNoteLabel.text = CWL("当前投屏画面：只读取本机正在显示的视频；不可用时停止，绝不用样图代替。")
            }
        }
    }

    private func startStream() {
        guard !engine.isRunning else { return }
        if selectedSource == .currentProjection, currentProjectionFrameProvider == nil {
            statusLabel.text = currentProjectionAvailabilityNote
                ?? CWL("当前投屏画面不可用，未开始；不会用样图代替。")
            return
        }
        frameID = 0
        payloads.removeAll()
        consecutiveMisses = 0
        didLogFailure = false
        previewView.image = nil
        _ = engine.start(now: ProcessInfo.processInfo.systemUptime)
        statusLabel.text = CWL("本地连续测试进行中…")
        scheduleTimer()
        log(.started)
        tick()
        refresh()
    }

    private func scheduleTimer() {
        timer?.invalidate()
        let timer = Timer(timeInterval: selectedCadence.interval, repeats: true) { [weak self] _ in
            self?.tick()
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func tick() {
        guard engine.isRunning else { return }
        frameID += 1
        let frame = NiuNavigationFrame(id: frameID,
                                       generation: engine.generation,
                                       cadence: selectedCadence)
        switch selectedSource {
        case .sample:
            consecutiveMisses = 0
            payloads[frame.id] = .image(renderSample(frameID: frame.id))
            submit(frame)
        case .currentProjection:
            guard let provider = currentProjectionFrameProvider, let buffer = provider() else {
                consecutiveMisses += 1
                statusLabel.text = currentProjectionAvailabilityNote
                    ?? CWL("当前投屏画面暂不可用（{1}/3）。", [String(describing: (consecutiveMisses))])
                if consecutiveMisses >= 3 {
                    stop(reason: CWL("当前投屏画面已不可用，连续测试已停止；未使用样图代替。"))
                }
                return
            }
            consecutiveMisses = 0
            payloads[frame.id] = .pixelBuffer(buffer)
            submit(frame)
        }
    }

    private func submit(_ frame: NiuNavigationFrame) {
        switch engine.submit(frame, now: ProcessInfo.processInfo.systemUptime) {
        case .started(let started):
            begin(started)
        case .queued(_, let replaced):
            if let replaced {
                payloads.removeValue(forKey: replaced.id)
            } else {
                statusLabel.text = CWL("本地回环忙：只保留 1 帧最新待处理画面。")
            }
        case .rejected(let rejected, _):
            payloads.removeValue(forKey: rejected.id)
        }
        refresh()
    }

    private func begin(_ frame: NiuNavigationFrame) {
        guard let payload = payloads.removeValue(forKey: frame.id) else {
            finish(frame, success: false, jpeg: nil)
            return
        }
        let profile = profile
        let mtuSize = mtuSize
        let protocolVersion = protocolVersion
        let quality = frame.id == 1
            ? NiuAdaptiveNavigationImageProfile.firstImageQuality
            : NiuAdaptiveNavigationImageProfile.subsequentImageQuality
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let image: UIImage?
            let videoFit: NiuBLEVideoFit?
            switch payload {
            case .image(let value):
                image = value
                videoFit = nil
            case .pixelBuffer(let value):
                image = Self.image(from: value)
                videoFit = NiuPhotoField.videoFit
            }
            var success = false
            var jpeg: Data?
            if let image {
                do {
                    let prepared = try NiuAdaptiveNavigationImagePreparer.prepare(
                        image: image,
                        profile: profile,
                        initialQuality: quality,
                        videoFit: videoFit
                    )
                    let result = NiuBLEProjectionLoopback.run(profile: profile,
                                                              image: prepared,
                                                              mtuSize: mtuSize,
                                                              protocolVersion: protocolVersion)
                    success = result.completed && result.integrityVerified
                    jpeg = prepared.jpegData
                } catch {
                    success = false
                }
            }
            DispatchQueue.main.async {
                self?.finish(frame, success: success, jpeg: jpeg)
            }
        }
    }

    private func finish(_ frame: NiuNavigationFrame,
                        success: Bool,
                        jpeg: Data?) {
        guard engine.isRunning, frame.generation == engine.generation else { return }
        switch engine.complete(frame,
                               success: success,
                               now: ProcessInfo.processInfo.systemUptime) {
        case .startNext(let next):
            begin(next)
        case .finished, .ignored:
            break
        }
        if let jpeg, let image = UIImage(data: jpeg) {
            previewView.image = image
        }
        if !success, !didLogFailure {
            didLogFailure = true
            log(.failed, failureCode: 1)
        }
        statusLabel.text = success
            ? CWL("最近一帧本地回环成功（未发送）。")
            : CWL("最近一帧本地回环失败（未发送）。")
        refresh()
    }

    private func stop(reason: String?) {
        guard engine.isRunning else {
            if let reason { statusLabel.text = reason }
            return
        }
        timer?.invalidate()
        timer = nil
        payloads.removeAll()
        engine.stop(now: ProcessInfo.processInfo.systemUptime)
        log(.stopped)
        statusLabel.text = reason ?? CWL("连续测试已停止，统计已冻结。")
        refresh()
    }

    private func enterBackground() {
        previewView.image = nil
        cancelSyncWork()
        stop(reason: CWL("已进入后台，连续测试已停止。"))
    }

    private func cancelSyncWork() {
        syncTimer?.invalidate()
        syncTimer = nil
        rateSyncTimer?.invalidate()
        rateSyncTimer = nil
        coordinator.invalidate(.cancelled)
        syncSimulation.reset()
        updateSyncLabel()
    }

    private func resetMetrics() {
        guard !engine.isRunning else {
            statusLabel.text = CWL("请先停止，再重置统计。")
            return
        }
        engine.resetMetrics()
        statusLabel.text = CWL("统计已重置（当前未运行）。")
        refresh()
    }

    private func log(_ phase: NiuNavigationStreamLogPhase,
                     failureCode: Int = 0,
                     local: Bool = true) {
        onDiagnosticEvent?(.navigationStream(NiuNavigationStreamLog(
            local: local,
            phase: phase,
            completedFrames: engine.metrics.completedFrames,
            failureCode: failureCode
        )))
    }

    private func requestRealRateSync() {
        guard let snapshot = navigationCapabilityProvider?(),
              let evidence = snapshot.evidence,
              requestRateSync != nil else {
            refresh()
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        _ = coordinator.update(evidence: evidence,
                               expectedGeneration: snapshot.expectedGeneration)
        let phase: NiuNavigationSyncPhase
        if case .failed = coordinator.phase {
            phase = coordinator.retry(now: now)
        } else {
            phase = coordinator.start(now: now)
        }
        guard case .pending(_, let attempt, _) = phase else {
            refresh()
            return
        }
        rateSyncTimer?.invalidate()
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            self?.tickRealRateSync()
        }
        RunLoop.main.add(timer, forMode: .common)
        rateSyncTimer = timer
        requestRateSync?(attempt, snapshot.expectedGeneration)
        refresh()
    }

    private func tickRealRateSync() {
        refresh()
        guard !coordinator.phase.isPending else { return }
        rateSyncTimer?.invalidate()
        rateSyncTimer = nil
        if case .failed(_, _, let reason) = coordinator.phase {
            log(reason == .timeout ? .timedOut : .failed,
                failureCode: reason.rawValue,
                local: false)
        }
    }

    func receiveRealRateSyncReply(_ reply: NiuNavigationRateSyncReply) {
        guard case .pending(let pendingGeneration, let pendingAttempt, _) = coordinator.phase else {
            refresh()
            return
        }
        guard reply.attempt == pendingAttempt, reply.generation == pendingGeneration else {
            refresh()
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        if let snapshot = navigationCapabilityProvider?() {
            _ = coordinator.update(evidence: snapshot.evidence,
                                   expectedGeneration: snapshot.expectedGeneration)
        } else {
            coordinator.invalidate(.revoked)
        }
        let accepted = coordinator.receive(reply.outcome,
                                           attempt: reply.attempt,
                                           generation: reply.generation,
                                           now: now)
        if accepted {
            switch coordinator.phase {
            case .confirmed:
                log(.syncConfirmed, local: false)
            case .failed(_, _, let reason):
                log(.failed, failureCode: reason.rawValue, local: false)
            default:
                break
            }
        }
        if accepted || !coordinator.phase.isPending {
            rateSyncTimer?.invalidate()
            rateSyncTimer = nil
        }
        refresh()
    }

    private func updateRealSyncUI(snapshot: NiuNavigationCapabilitySnapshot?,
                                  liveState: NiuNavigationAuthorizationState) {
        guard snapshot != nil else {
            realSyncLabel.text = CWL("真实速率同步：未接入可提供语义能力与速率同步的已授权适配器。")
            realSyncButton.isEnabled = false
            return
        }
        guard snapshot?.evidence != nil else {
            realSyncLabel.text = CWL("真实速率同步不可用：当前没有通过校验的已授权适配器会话。")
            realSyncButton.isEnabled = false
            return
        }
        switch coordinator.phase {
        case .pending(_, let attempt, let elapsed):
            realSyncLabel.text = CWL("真实速率同步：等待适配器确认（第 {1} 次，已 {2} 毫秒）。", [String(describing: (attempt)), String(describing: (elapsed))])
            realSyncButton.isEnabled = false
        case .confirmed:
            realSyncLabel.text = CWL("真实速率同步：适配器已确认（仅真实通道）。")
            realSyncButton.isEnabled = false
        case .failed(_, _, let reason):
            realSyncLabel.text = CWL("真实速率同步：{1}可重试。", [String(describing: (reason.detail))])
            realSyncButton.isEnabled = liveState == .rateNotReady && requestRateSync != nil
        case .unavailable(let state):
            realSyncLabel.text = CWL("真实速率同步不可用：{1}", [String(describing: (state.detail))])
            realSyncButton.isEnabled = false
        case .idle:
            if liveState == .rateNotReady, requestRateSync != nil {
                realSyncLabel.text = CWL("真实速率同步：通道已就绪但速率尚未确认。")
                realSyncButton.isEnabled = true
            } else {
                realSyncLabel.text = CWL("真实速率同步不可用：{1}", [String(describing: (liveState.detail))])
                realSyncButton.isEnabled = false
            }
        }
    }

    private func startSyncSimulation() {
        guard syncTimer == nil else { return }
        let scenario = NiuNavigationLocalScenario.allCases[
            max(0, min(syncScenarioControl.selectedSegmentIndex, 1))
        ]
        _ = syncSimulation.start(scenario, now: ProcessInfo.processInfo.systemUptime)
        updateSyncLabel()
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            self?.tickSyncSimulation()
        }
        RunLoop.main.add(timer, forMode: .common)
        syncTimer = timer
    }

    private func tickSyncSimulation() {
        let phase = syncSimulation.tick(now: ProcessInfo.processInfo.systemUptime)
        updateSyncLabel()
        switch phase {
        case .succeeded:
            syncTimer?.invalidate()
            syncTimer = nil
            log(.syncConfirmed)
        case .timedOut:
            syncTimer?.invalidate()
            syncTimer = nil
            log(.timedOut)
        default:
            break
        }
    }

    private func updateSyncLabel() {
        switch syncSimulation.phase {
        case .idle:
            syncLabel.text = CWL("尚未演练。本地演练不使用任何真实授权或速率命令。")
        case .running(let scenario, let elapsed):
            syncLabel.text = CWL("本地演练（{1}）进行中 · {2} 毫秒；不发送命令。", [String(describing: (scenario.title)), String(describing: (elapsed))])
        case .succeeded(let elapsed):
            syncLabel.text = CWL("本地演练成功 · {1} 毫秒（仅本地，不代表真实速率同步）。", [String(describing: (elapsed))])
        case .timedOut(let elapsed):
            syncLabel.text = CWL("本地演练超时 · {1} 毫秒（真实计时 5 秒，不代表真实通道）。", [String(describing: (elapsed))])
        }
    }

    private func refresh() {
        let now = ProcessInfo.processInfo.systemUptime
        let snapshot = navigationCapabilityProvider?()
        if let snapshot {
            _ = coordinator.update(evidence: snapshot.evidence,
                                   expectedGeneration: snapshot.expectedGeneration)
            _ = coordinator.expireIfNeeded(now: now)
        } else {
            coordinator.detach()
        }
        let liveState = displayedLiveState(
            evidence: snapshot?.evidence,
            expectedGeneration: snapshot?.expectedGeneration ?? expectedGeneration
        )
        capabilityLabel.text = CWL("本机手动能力（仅提示）：{1} · {2}", [String(describing: (localCapability.title)), String(describing: (localCapability.guidance))])
        authorizationLabel.text = CWL("真实通道：{1}", [String(describing: (liveState.detail))])
        updateRealSyncUI(snapshot: snapshot, liveState: liveState)

        let metrics = engine.metrics
        let percent = metrics.successPercent.map { String(format: "%.0f%%", $0) } ?? "—"
        let latency = metrics.meanLatencyMilliseconds.map { String(format: "%.0f ms", $0) } ?? "—"
        let fps = metrics.successfulFPS(at: now).map { String(format: "%.2f FPS", $0) } ?? "—"
        metricsLabel.text = CWL("本地回环 · 采集 {1} · 处理 {2} · 失败 {3} · 丢弃 {4}\n完成 {5} · 成功帧 {6} · 成功 {7} · 平均完成 {8} · 成功帧率 {9}（本地，不代表车辆 ACK）", [String(describing: (metrics.capturedFrames)), String(describing: (metrics.acceptedFrames)), String(describing: (metrics.failedFrames)), String(describing: (metrics.droppedFrames)), String(describing: (metrics.completedFrames)), String(describing: (metrics.successfulFrames)), String(describing: (percent)), String(describing: (latency)), String(describing: (fps))])
        startButton.isEnabled = !engine.isRunning
        stopButton.isEnabled = engine.isRunning
        resetButton.isEnabled = !engine.isRunning && metrics.capturedFrames > 0
    }

    /// Confirmation alone is not readiness: the fresh evidence must still be
    /// structurally valid (session, generation, connection, capability,
    /// availability and transport), so only `.rateNotReady` can be upgraded.
    private func displayedLiveState(evidence: NiuNavigationAuthorizationEvidence?,
                                    expectedGeneration: Int) -> NiuNavigationAuthorizationState {
        guard let evidence else { return .noSession }
        let state = evidence.state(expectedGeneration: expectedGeneration)
        if case .rateNotReady = state,
           coordinator.phase.isConfirmed,
           coordinator.evidence == evidence {
            return .ready(generation: evidence.generation)
        }
        return state
    }

    private func renderSample(frameID: Int) -> UIImage {
        let width = max(32, profile.width)
        let height = max(32, profile.height)
        let size = CGSize(width: width, height: height)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            let cg = context.cgContext
            cg.setFillColor(UIColor.black.cgColor)
            cg.fill(CGRect(origin: .zero, size: size))
            cg.setStrokeColor(UIColor.systemGreen.cgColor)
            cg.setLineWidth(max(3, size.width * 0.04))
            cg.move(to: CGPoint(x: size.width * 0.08, y: size.height * 0.78))
            cg.addLine(to: CGPoint(x: size.width * 0.5, y: size.height * 0.35))
            cg.addLine(to: CGPoint(x: size.width * 0.92, y: size.height * 0.62))
            cg.strokePath()
            let phase = CGFloat(frameID % 90) / 90
            let marker = CGPoint(x: size.width * (0.08 + 0.84 * phase),
                                 y: size.height * 0.5)
            cg.setFillColor(UIColor.systemBlue.cgColor)
            cg.fillEllipse(in: CGRect(x: marker.x - 14, y: marker.y - 14, width: 28, height: 28))
            let stamp = String(format: "%.2f", Date().timeIntervalSince1970)
            let text = CWL("帧 {1} · {2}", [String(describing: (frameID)), String(describing: (stamp))]) as NSString
            text.draw(at: CGPoint(x: 10, y: 10), withAttributes: [
                .font: UIFont.monospacedDigitSystemFont(ofSize: max(10, size.width * 0.045),
                                                        weight: .semibold),
                .foregroundColor: UIColor.white
            ])
        }
    }

    fileprivate nonisolated static func image(from buffer: CVPixelBuffer) -> UIImage? {
        let ciImage = CIImage(cvPixelBuffer: buffer)
        let extent = ciImage.extent
        guard extent.width > 0, extent.height > 0 else { return nil }
        let limit = CGFloat(NiuAdaptiveNavigationImagePreparer.maximumDecodedPixelSize)
        let scale = min(1, limit / max(extent.width, extent.height))
        let bounded = scale < 1
            ? ciImage.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            : ciImage
        guard let cgImage = niuContinuousNavigationCIContext.createCGImage(bounded,
                                                                           from: bounded.extent) else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }
}

// MARK: - NIU live authorization adapter (KQi/Link handshake)

/// Trusted in-process factory. Returns nil when no vehicle credentials are
/// stored or the connection does not match; the host then reports an explicit
/// unavailable/missing-credential start instead of falling back.
final class NiuKqiLiveAdapterFactory: NiuLiveVehicleAdapterFactory {
    private weak var controller: NiuBluetoothViewController?

    init(controller: NiuBluetoothViewController) {
        self.controller = controller
    }

    func makeLiveSession(for context: NiuLiveVehicleConnectionContext)
        -> NiuLiveVehicleAdapterSession? {
        guard let controller,
              let credentials = NiuKqiCredentialVault.shared.current(for: context.peerIdentifier),
              context.connectionGeneration > 0,
              [10, 20, 21].contains(context.protocolVersion) else { return nil }
        return NiuKqiLiveAdapterSession(
            context: context,
            credentials: credentials,
            controller: controller,
            authorizedCapabilityResolver: { [weak controller] context in
                controller?.kqiAuthorizedCapabilities(for: context)
            }
        )
    }
}

/// Kqi authenticates first. Projection and image objects are bound only when a
/// trusted host injects already-context-bound objects after the handshake;
/// declaring capabilities before they exist would be a lie.
final class NiuKqiLiveAdapterSession: NiuLiveVehicleAdapterSession,
                                     NiuLiveVehicleAdapterAuthorizedCapabilities {
    let authorizationProvider: NiuVehicleAuthorizationProvider
    let capabilities: NiuLiveAdapterCapabilitySet = []
    let boundContext: NiuLiveVehicleConnectionContext
    var projectionStatusSource: AnyObject? { nil }
    var bluetoothNavigationSource: AnyObject? { nil }

    private let authorizedCapabilityResolver: ((NiuLiveVehicleConnectionContext)
        -> NiuLiveVehicleAuthorizedCapabilities?)?

    init(context: NiuLiveVehicleConnectionContext,
         credentials: NiuKqiCredentials,
         controller: NiuBluetoothViewController,
         authorizedCapabilityResolver: ((NiuLiveVehicleConnectionContext)
            -> NiuLiveVehicleAuthorizedCapabilities?)? = nil) {
        boundContext = context
        self.authorizedCapabilityResolver = authorizedCapabilityResolver
        authorizationProvider = NiuKqiAuthorizationProvider(
            credentials: credentials,
            controller: controller,
            peer: context.peerIdentifier,
            generation: context.connectionGeneration
        )
    }

    func authorizedCapabilities() -> NiuLiveVehicleAuthorizedCapabilities? {
        guard authorizationProvider.authorizedConnectionGeneration
                == boundContext.connectionGeneration else { return nil }
        return authorizedCapabilityResolver?(boundContext)
    }
}

final class NiuPhoneHotspot20: NiuHotspotBusiness, NiuDashboardHotspotBusiness {
    private weak var host: NiuBluetoothViewController?
    let protocolVersion: Int
    private let canBus: Bool
    private let key: (_ protectedDataAvailable: Bool, _ freshValidation: Bool) -> String?
    private let invalidateGrant: () -> Void
    let generation: UInt32
    let vehicleName: String
    let supportsVehicleNetwork: Bool?
    let verifiedFXProTicket: Bool
    private var phoneHotspotAttempt = false
    private var selectedModel: NiuModelIdentity?
    private var selectedPreset: NiuPreset?
    private var selectedMode: NiuWifiLinkMode?
    private var fxChallengeGate = NiuHotspotChallengeGate()
    private var fxTimedOutWithoutResponse = false
    private(set) var phoneHotspotObservationInvalidated = false
    fileprivate var lastPhoneQueryResult: NiuHotspotResult?
    private var phoneHotspotRejected = false
    fileprivate var phoneHotspotObservingReadOnly = false
    private var lateSetupResponseTracker = NiuHotspotSetupResponseTracker()
    private var observationDemultiplexer = NiuHotspotObservationDemultiplexer()
    private var credentialAvailable: Bool {
        host != nil && key(UIApplication.shared.isProtectedDataAvailable, false) != nil
    }
    private var freshWriteKey: String? {
        let protected = UIApplication.shared.isProtectedDataAvailable
        guard protected, host != nil,
              !phoneHotspotRejected,
              !observationDemultiplexer.hasPendingSetupCandidate else { return nil }
        return key(protected, true)
    }
    /// Sensitive writes, repair and credential submissions always require a fresh
    /// unlocked vault check instead of reusing the status-poll continuity stamp.
    var writeAuthorizationValid: Bool { freshWriteKey != nil }
    /// Effective authorization for the bound hotspot adapter/polling path.
    /// A late rejection or a currently buffered partial late-setup response
    /// blocks projectionSessionIsActive/supportsSetup immediately, not only on
    /// the next read.
    var authorized: Bool {
        credentialAvailable && !phoneHotspotRejected &&
            !observationDemultiplexer.hasPendingSetupCandidate
    }
    var navigationIdle: Bool { host?.networkIdle(self) == true }
    var phoneHotspotCompatibilityAttemptActive: Bool { phoneHotspotAttempt }
    var phoneHotspotCompatibilityAttemptStillSelected: Bool {
        guard phoneHotspotAttempt, let mode = selectedMode else { return false }
        let settings = NiuVideoSettings.load()
        let currentMode = NiuWifiLinkSettings.load().mode
        return currentMode == mode &&
            settings.model == selectedModel &&
            NiuModelStore.load() == selectedModel &&
            settings.preset == selectedPreset &&
            NiuPhoneHotspotCompatibility.applies(model: selectedModel, mode: mode)
    }
    fileprivate func fxPreparationFrames(now: Int = Int(Date().timeIntervalSince1970)) -> [Data]? {
        guard phoneHotspotCompatibilityAttemptStillSelected, navigationIdle,
              let secret = freshWriteKey else { return nil }
        return NiuHotspot20.fxPro2025PreparationFrames(sessionKey: secret, now: now)
    }
    var fxChallengeLimitReached: Bool { fxChallengeGate.isLimitReached }
    var fxChallengeCount: Int { fxChallengeGate.accepted.count }
    var supportsPhoneHotspotCompatibility: Bool {
        guard protocolVersion == 21 else { return false }
        let mode = NiuWifiLinkSettings.load().mode
        let settings = NiuVideoSettings.load()
        return mode == .phoneHotspot &&
            NiuPhoneHotspotCompatibility.applies(model: settings.model, mode: mode)
    }
    fileprivate func hasAnsweredFXChallenge(_ challenge: Data) -> Bool {
        fxChallengeGate.isDuplicate(challenge)
    }
    fileprivate func notePhoneHotspotReadOnlyObservation() {
        fxTimedOutWithoutResponse = true
        armPhoneHotspotLateResponseMonitoring()
    }

    private func armPhoneHotspotLateResponseMonitoring() {
        phoneHotspotObservingReadOnly = true
        lateSetupResponseTracker.reset()
        observationDemultiplexer.reset()
    }
    fileprivate var phoneHotspotObservationHasPendingSetupFrame: Bool {
        phoneHotspotAttempt && phoneHotspotObservingReadOnly &&
            !phoneHotspotObservationInvalidated &&
            observationDemultiplexer.hasPendingSetupCandidate
    }
    @discardableResult
    fileprivate func invalidatePhoneHotspotObservation() -> Bool {
        guard phoneHotspotAttempt, phoneHotspotObservingReadOnly,
              !phoneHotspotObservationInvalidated else { return false }
        phoneHotspotObservationInvalidated = true
        phoneHotspotRejected = true
        invalidateGrant()
        observationDemultiplexer.reset()
        return true
    }
    fileprivate func consumeObservedPhoneHotspotNotification(_ data: Data)
        -> [NiuHotspotObservationDemultiplexerEvent] {
        guard phoneHotspotAttempt, phoneHotspotObservingReadOnly,
              !phoneHotspotObservationInvalidated, !phoneHotspotRejected,
              credentialAvailable,
              phoneHotspotCompatibilityAttemptStillSelected else { return [] }
        return observationDemultiplexer.consume(data)
    }
    fileprivate func handleLatePhoneHotspotSetupFrame(_ frame: Data) -> NiuHotspotSetupResponseEvent {
        let event = lateSetupResponseTracker.consume(frame)
        if case .invalidated = event {
            phoneHotspotObservationInvalidated = true
            phoneHotspotRejected = true
            invalidateGrant()
            observationDemultiplexer.reset()
        }
        return event
    }
    fileprivate func takeFXSecondaryChallengeReply(_ challenge: Data) -> Data? {
        guard phoneHotspotCompatibilityAttemptStillSelected,
              !phoneHotspotObservationInvalidated,
              navigationIdle, let secret = freshWriteKey,
              let reply = NiuHotspotSecondaryChallenge.reply(to: challenge, sessionKey: secret),
              fxChallengeGate.record(challenge)
        else { return nil }
        return reply
    }

    init(host: NiuBluetoothViewController, generation: UInt32, name: String,
         protocolVersion: Int, canBus: Bool, vehicleNetwork: Bool?,
         verifiedFXProTicket: Bool = false,
         key: @escaping (_ protectedDataAvailable: Bool, _ freshValidation: Bool) -> String?,
         invalidateGrant: @escaping () -> Void = {}) {
        self.supportsVehicleNetwork = vehicleNetwork
        self.verifiedFXProTicket = verifiedFXProTicket
        self.host = host
        self.protocolVersion = protocolVersion
        self.canBus = canBus
        self.generation = generation
        self.vehicleName = name
        self.key = key
        self.invalidateGrant = invalidateGrant
    }

    private var dashboardAPAttempt = false
    private(set) var dashboardReadBlocked = true
    private func clearPhoneHotspotAttempt() {
        invalidateGrant()
        dashboardAPAttempt = false
        phoneHotspotAttempt = false
        selectedModel = nil
        selectedPreset = nil
        selectedMode = nil
        fxChallengeGate.reset()
        fxTimedOutWithoutResponse = false
        phoneHotspotObservationInvalidated = false
        lastPhoneQueryResult = nil
        phoneHotspotRejected = false
        phoneHotspotObservingReadOnly = false
        lateSetupResponseTracker.reset()
        observationDemultiplexer.reset()
    }

    func startHotConfig(_ profile: NiuNetworkProfile, type: Int, generation: UInt32,
                        completion: @escaping (NiuNetworkReply) -> Void) {
        // `type` belongs to the SDK protocol interface (1 only); page scene
        // numbers must not be mapped into it. Phone hotspot carries
        // sup_conf_network=false while unknown capability stays rejected.
        guard type == 1, supportsVehicleNetwork == false else { completion(.rejected); return }
        clearPhoneHotspotAttempt()
        submit(profile, generation: generation, completion: completion)
    }

    func startPhoneHotspotCompatibility(_ profile: NiuNetworkProfile, generation: UInt32,
                                        completion: @escaping (NiuNetworkReply) -> Void) {
        let settings = NiuVideoSettings.load()
        let mode = NiuWifiLinkSettings.load().mode
        guard (supportsVehicleNetwork != nil || verifiedFXProTicket),
              supportsPhoneHotspotCompatibility,
              mode == .phoneHotspot,
              profile.valid, !profile.password.isEmpty,
              generation == self.generation, writeAuthorizationValid, navigationIdle else {
            clearPhoneHotspotAttempt()
            completion(.rejected)
            return
        }
        // Deliberately skip the legacy status preflight: compatibility setup
        // does not require an already-valid idle snapshot, but it still
        // requires an authorized session and a genuinely idle navigation slot.
        clearPhoneHotspotAttempt()
        selectedModel = settings.model
        selectedPreset = settings.preset
        selectedMode = mode
        phoneHotspotAttempt = true
        guard let host,
              let write = NiuHotspot20.configureFXPhone(ssid: profile.ssid, password: profile.password)
        else {
            clearPhoneHotspotAttempt()
            completion(.rejected)
            return
        }
        host.sendNetwork(write, owner: self, timeout: 3.2) { [weak self] reply in
            guard let self else { completion(.rejected); return }
            if reply == nil, self.fxTimedOutWithoutResponse,
               self.writeAuthorizationValid, self.navigationIdle,
               self.phoneHotspotCompatibilityAttemptStillSelected,
               !self.phoneHotspotObservationInvalidated,
               generation == self.generation {
                self.fxTimedOutWithoutResponse = false
                // Clean confirmed write (or queued without-response write) with
                // no ACK/error/refusal/partial response: read-only verification
                // only; never fabricate acceptance.
                completion(.observing)
                return
            }
            self.fxTimedOutWithoutResponse = false
            guard reply != nil, self.writeAuthorizationValid, self.navigationIdle,
                  generation == self.generation else {
                self.clearPhoneHotspotAttempt()
                completion(.rejected)
                return
            }
            // Only the explicit 0x93 success ACK may approve this request; a
            // successful GATT write without it is never accepted.
            switch write.result {
            case .success:
                let accepted = reply == Data([1])
                if accepted {
                    // Polling begins after explicit acceptance as well; keep
                    // late setup rejection/busy monitoring armed without
                    // changing the accepted reply itself.
                    self.armPhoneHotspotLateResponseMonitoring()
                } else {
                    self.clearPhoneHotspotAttempt()
                }
                completion(accepted ? .accepted : .rejected)
            case .statusCode(let code):
                self.clearPhoneHotspotAttempt()
                completion(.statusCode(code))
            case .wifiOccupied:
                self.clearPhoneHotspotAttempt()
                completion(.channelOccupied)
            case .bluetoothOccupied:
                self.clearPhoneHotspotAttempt()
                completion(.bluetoothOccupied)
            case .abnormalCode(let code):
                self.clearPhoneHotspotAttempt()
                completion(.abnormal(code))
            default:
                self.clearPhoneHotspotAttempt()
                completion(.rejected)
            }
        }
    }

    /// Re-arms read-only polling after a user-bound same-device reauthorization.
    /// This never writes credentials or profiles; it only arms the in-memory
    /// attempt snapshot for the current eligible phone-hotspot session/model.
    func resumePhoneHotspotPollingAfterAuthorization() -> Bool {
        let settings = NiuVideoSettings.load()
        let mode = NiuWifiLinkSettings.load().mode
        guard host != nil, credentialAvailable, [20, 21].contains(protocolVersion),
              mode == .phoneHotspot,
              NiuPhoneHotspotCompatibility.applies(model: settings.model, mode: mode) else {
            return false
        }
        selectedModel = settings.model
        selectedPreset = settings.preset
        selectedMode = mode
        phoneHotspotAttempt = true
        phoneHotspotObservationInvalidated = false
        phoneHotspotRejected = false
        phoneHotspotObservingReadOnly = true
        fxTimedOutWithoutResponse = false
        fxChallengeGate.reset()
        lateSetupResponseTracker.reset()
        observationDemultiplexer.reset()
        return true
    }

    func startVehicleNetwork(_ profile: NiuNetworkProfile, generation: UInt32,
                             completion: @escaping (NiuNetworkReply) -> Void) {
        guard supportsVehicleNetwork == true else { completion(.rejected); return }
        clearPhoneHotspotAttempt()
        submit(profile, generation: generation, completion: completion)
    }

    func beginDashboardStatusCheck(generation: UInt32) -> Bool {
        dashboardReadBlocked = true
        guard NiuDashboardAP.selected(), writeAuthorizationValid, navigationIdle, generation == self.generation,
              host != nil, protocolVersion == 21, UIApplication.shared.isProtectedDataAvailable else { return false }
        clearPhoneHotspotAttempt()
        dashboardAPAttempt = true
        return true
    }

    func prepareDashboard(generation: UInt32, completion: @escaping (NiuNetworkReply) -> Void) {
        guard writeAuthorizationValid, navigationIdle, generation == self.generation else { completion(.rejected); return }
        clearPhoneHotspotAttempt()
        if NiuDashboardAP.selected() {
            // NX Pro requests AP mode before polling 10 00 56. A cold AP does
            // not yet have a valid IP to return for the ordinary preflight.
            guard let host, protocolVersion == 21, UIApplication.shared.isProtectedDataAvailable else {
                completion(.rejected); return
            }
            dashboardAPAttempt = true
            requestDashboardAP(host: host, generation: generation, completion: completion)
            return
        }
        readTCPStatus(type: 1, generation: generation) { [weak self] data in
            guard let self, let host = self.host, self.writeAuthorizationValid, self.navigationIdle,
                  generation == self.generation, let data else { completion(.rejected); return }
            switch NiuDashboardPrepareDecision.decide(NiuProjectionStatusDecoder.preflight(data)) {
            case .observe:
                // Existing joining state: read-only verification, never resubmit.
                completion(.observing)
                return
            case .reuse:
                // Existing TCP service: read-only verification, never resubmit or
                // claim the vehicle accepted opening the AP.
                completion(.reusing)
                return
            case .reject:
                completion(.rejected)
                return
            case .submit:
                break
            }
            self.requestDashboardAP(host: host, generation: generation, completion: completion)
        }
    }

    private func requestDashboardAP(host: NiuBluetoothViewController, generation: UInt32,
                                    completion: @escaping (NiuNetworkReply) -> Void) {
        guard let write = NiuHotspot20.prepareDashboard(protocolVersion: self.protocolVersion,
            protectedDataAvailable: UIApplication.shared.isProtectedDataAvailable)
        else { completion(.rejected); return }
        host.sendNetwork(write, owner: self, timeout: 3.2) { [weak self] reply in
            guard let self, self.writeAuthorizationValid, self.navigationIdle,
                  generation == self.generation, reply != nil else {
                completion(.rejected); return
            }
            switch write.result {
            case .success:
                completion(reply == Data([1]) ? .dashboardRequested : .rejected)
            case .statusCode(let code):
                completion(.statusCode(code))
            case .wifiOccupied:
                completion(.channelOccupied)
            case .bluetoothOccupied:
                completion(.bluetoothOccupied)
            case .abnormalCode(let code):
                completion(.abnormal(code))
            default:
                completion(.rejected)
            }
        }
    }

    private func submit(_ profile: NiuNetworkProfile, generation: UInt32,
                        completion: @escaping (NiuNetworkReply) -> Void) {
        guard profile.valid, !profile.password.isEmpty, generation == self.generation,
              writeAuthorizationValid, navigationIdle else { completion(.rejected); return }
        readTCPStatus(type: 1, generation: generation) { [weak self] data in
            guard let self, let host = self.host, self.navigationIdle, self.writeAuthorizationValid, let data else {
                completion(.rejected); return
            }
            let strictReady: Bool
            if case .success(let snapshot) = NiuProjectionStatusDecoder.decode(data) {
                strictReady = snapshot.reportsTCPReady
            } else {
                strictReady = false
            }
            switch NiuExternalNetworkPreflightDecision.decide(
                NiuProjectionStatusDecoder.preflight(data), strictReportsReady: strictReady) {
            case .reuse: completion(.reusing); return
            case .observe: completion(.observing); return
            case .reject: completion(.rejected); return
            case .submit: break
            }
            guard let write = NiuHotspot20.configure(ssid: profile.ssid, password: profile.password,
                protocolVersion: self.protocolVersion,
                protectedDataAvailable: UIApplication.shared.isProtectedDataAvailable,
                vehicleNetwork: self.supportsVehicleNetwork == true)
            else { completion(.rejected); return }
            host.sendNetwork(write, owner: self, timeout: 3.2) { reply in
                guard reply != nil else { completion(.rejected); return }
                switch write.result {
                case .success:
                    completion(reply == Data([1]) ? .accepted : .rejected)
                case .statusCode(let code):
                    completion(.statusCode(code))
                case .wifiOccupied:
                    completion(.channelOccupied)
                case .bluetoothOccupied:
                    completion(.bluetoothOccupied)
                case .abnormalCode(let code):
                    completion(.abnormal(code))
                default:
                    completion(.rejected)
                }
            }
        }
    }

    func readTCPStatus(type: Int, generation: UInt32, completion: @escaping (Data?) -> Void) {
        let dashboard = dashboardAPAttempt
        guard !dashboard || NiuDashboardAP.selected() else { completion(nil); return }
        guard let host, type == 1, generation == self.generation,
              let secret = key(UIApplication.shared.isProtectedDataAvailable, false),
              let read = try? NiuHotspot20.query(key: secret, protocolVersion: protocolVersion,
                                                  canBus: !dashboard && canBus) else { completion(nil); return }
        host.sendNetwork(read, owner: self, timeout: 1.3) { [weak self] data in
            guard let self, self.authorized, self.navigationIdle,
                  generation == self.generation, dashboard == self.dashboardAPAttempt,
                  !dashboard || NiuDashboardAP.selected() else { completion(nil); return }
            if dashboard {
                // A valid business refusal must not be mistaken for an unreadable status.
                let status = data.flatMap(NiuDashboardAP.status)
                switch read.result {
                case .wifiOccupied, .bluetoothOccupied, .abnormalCode, .statusCode:
                    self.dashboardReadBlocked = true
                default:
                    // Even a noncanonical AP record may still carry an address.
                    self.dashboardReadBlocked = status == nil && data?.count == 40 &&
                        data?.dropFirst(4).prefix(4).contains(where: { $0 != 0 }) == true
                }
                completion(status)
                return
            }
            completion(data?.count == 40 ? data : nil)
        }
    }

    /// NX direct preflight only: forwards the validated NiuHotspot20 query
    /// business result (wifiOccupied / bluetoothOccupied / abnormalCode) while
    /// keeping the existing readTCPStatus 40-byte-only contract unchanged.
    func readDirectPreflightStatus(generation: UInt32,
                                   completion: @escaping (NiuBLEDirectQueryObservation) -> Void) {
        guard let host, generation == self.generation,
              let secret = key(UIApplication.shared.isProtectedDataAvailable, false),
              let read = try? NiuHotspot20.query(key: secret, protocolVersion: protocolVersion,
                                                  canBus: canBus) else {
            completion(.noData)
            return
        }
        host.sendNetwork(read, owner: self, timeout: 1.3) { [weak self] data in
            guard let self, self.authorized, self.navigationIdle,
                  generation == self.generation else {
                completion(.noData)
                return
            }
            switch read.result {
            case .wifiOccupied:
                completion(.wifiOccupied)
            case .bluetoothOccupied:
                completion(.bluetoothOccupied)
            case .abnormalCode(let code):
                completion(.abnormalCode(code))
            case .success:
                if let data, data.count == 40 {
                    completion(.status(data))
                } else {
                    completion(.invalid)
                }
            case .rejected:
                completion(.invalid)
            case .pending, .statusCode(_):
                if let data, data.count == 40 {
                    completion(.status(data))
                } else if data != nil {
                    completion(.invalid)
                } else {
                    completion(.noData)
                }
            }
        }
    }
    func readPhoneHotspotCompatibilityStatus(generation: UInt32,
                                             completion: @escaping (Data?) -> Void) {
        guard let host, phoneHotspotCompatibilityAttemptStillSelected,
              !phoneHotspotObservationInvalidated, !phoneHotspotRejected,
              [20, 21].contains(protocolVersion),
              generation == self.generation, authorized, navigationIdle else {
            completion(nil); return
        }
        if !observationDemultiplexer.isIdle {
            if observationDemultiplexer.hasPendingStatusFrame {
                observationDemultiplexer.reset()
            }
            completion(nil)
            return
        }
        let read = NiuHotspot20.queryFXPhone()
        host.sendNetwork(read, owner: self, timeout: 1.3) { [weak self] data in
            guard let self,
                  self.phoneHotspotCompatibilityAttemptStillSelected,
                  !self.phoneHotspotObservationInvalidated, !self.phoneHotspotRejected,
                  self.navigationIdle, generation == self.generation else {
                completion(nil); return
            }
            if data == nil, !self.observationDemultiplexer.isIdle,
               self.phoneHotspotObservingReadOnly {
                if self.observationDemultiplexer.hasPendingStatusFrame {
                    self.observationDemultiplexer.reset()
                } else {
                    _ = self.invalidatePhoneHotspotObservation()
                }
                completion(nil)
                return
            }
            guard self.authorized else { completion(nil); return }
            switch read.result {
            case .wifiOccupied, .bluetoothOccupied:
                _ = self.invalidatePhoneHotspotObservation()
                completion(nil)
                return
            case .rejected, .abnormalCode, .statusCode:
                // A read response without a host ends this poll, not the vehicle session.
                completion(nil)
                return
            case .success, .pending:
                break
            }
            if read.hasPartialResponse || self.observationDemultiplexer.hasPendingStatusFrame {
                if self.observationDemultiplexer.hasPendingStatusFrame { self.observationDemultiplexer.reset() }
                completion(nil)
                return
            }
            completion(data?.count == 40 ? data : nil)
        }
    }
    func readHotspotStatus(generation: UInt32, completion: @escaping (Data?) -> Void) {
        guard supportsVehicleNetwork == true else { completion(nil); return }
        readTCPStatus(type: 1, generation: generation, completion: completion)
    }
}

final class NiuKqiAuthorizationProvider: NiuVehicleAuthorizationProvider {
    let isLiveAuthorizedAdapter = true
    private(set) var authorizedConnectionGeneration: UInt64?
    /// Kqi can start its real handshake before it is authorized. The engine only
    /// accepts a granted reply, and the host still rechecks the authorized
    /// generation before any capability is published.
    var readyToAuthenticateGeneration: UInt64? { generation }

    private var photoKey: String?
    private var photoLiveContinuity = NiuPhotoLiveContinuityGate()
    private var hotspotAdapterID: UUID?
    private var hotspotGrantContinuity = NiuHotspotGrantGate()
    func phoneHotspot(_ binding: NiuLiveVehicleConnectionContext, host: NiuBluetoothViewController) -> NiuPhoneHotspot20? {
        guard [20, 21].contains(binding.protocolVersion),
              binding.peerIdentifier == peer,
              credentials.projectionFeatures?["wifi_navigation"] != false,
              let token = UInt32(exactly: generation), token > 0, generation == binding.connectionGeneration,
              authorizedConnectionGeneration == generation, photoKey != nil else { return nil }
        // Keep unknown distinct from false: false uses the manual hotspot route,
        // true uses the vehicle-network route, and a missing flag stays
        // unverified unless the read-only device ticket was verified against the
        // active phone-hotspot credential for this eligible model/session. Only
        // explicit wifi_navigation=false blocks.
        let vehicleNetwork = credentials.projectionFeatures?["sup_conf_network"]
        let verifiedFXProTicket = host.fxProTicketVerifiedForCurrentSession(peer: peer,
                                                                            credentials: credentials)
        guard credentials.protocolVersion == binding.protocolVersion ||
              (credentials.protocolVersion == 20 && binding.protocolVersion == 21 &&
               (verifiedFXProTicket || host.phoneHotspotLegacyNoTicketAuthorized(peer: peer, credentials: credentials)))
        else { return nil }
        guard credentials.projectionFeatures?["wifi_navigation"] == true || verifiedFXProTicket else {
            return nil
        }
        let adapterID = UUID()
        hotspotAdapterID = adapterID
        hotspotGrantContinuity.invalidate()
        return NiuPhoneHotspot20(host: host, generation: token,
            name: credentials.vehicleLabel ?? credentials.bleName ?? credentials.maskedMac,
            protocolVersion: binding.protocolVersion,
            canBus: credentials.projectionFeatures?["can_bus"] == true,
            vehicleNetwork: vehicleNetwork,
            verifiedFXProTicket: verifiedFXProTicket,
            key: { [weak self] protectedDataAvailable, freshValidation in
                guard let self else { return nil }
                return self.hotspotKey(adapterID: adapterID,
                                       binding: binding,
                                       protectedDataAvailable: protectedDataAvailable,
                                       freshValidation: freshValidation)
            },
            invalidateGrant: { [weak self] in
                self?.hotspotGrantContinuity.invalidate()
            })
    }

    private func currentHotspotGrantRoute() -> NiuHotspotGrantRoute? {
        let mode = NiuWifiLinkSettings.load().mode
        if mode == .phoneHotspot { return .phoneHotspot }
        if mode == .instrumentWiFi, NiuDashboardAP.selected() { return .compatibleWiFi }
        return nil
    }

    /// Returns the session key only after a full unlocked check or an unchanged
    /// in-memory stamp for the same adapter, route, binding and vault revision.
    private func hotspotKey(adapterID: UUID,
                            binding: NiuLiveVehicleConnectionContext,
                            protectedDataAvailable: Bool,
                            freshValidation: Bool) -> String? {
        guard hotspotAdapterID == adapterID,
              binding.peerIdentifier == peer,
              binding.connectionGeneration > 0,
              authorizedConnectionGeneration == binding.connectionGeneration,
              let key = photoKey else {
            hotspotGrantContinuity.invalidate()
            return nil
        }
        let route = currentHotspotGrantRoute()
        if let route {
            let allowed = hotspotGrantContinuity.authorized(
                adapterID: adapterID,
                binding: binding,
                route: route,
                protectedDataAvailable: protectedDataAvailable,
                authorized: credentials,
                hasSessionKey: true,
                authorizedGeneration: authorizedConnectionGeneration,
                freshValidation: freshValidation,
                currentRevision: { NiuKqiCredentialVault.shared.validationRevision() },
                loadSnapshot: { NiuKqiCredentialVault.shared.credentialSnapshot() })
            return allowed ? key : nil
        }
        // Ordinary dashboard Wi-Fi, Wi-Fi Direct and other routes keep the
        // original per-check credential validation unchanged.
        hotspotGrantContinuity.invalidate()
        guard NiuKqiCredentialVault.shared.boundPeerDigest()
                == NiuLocalDashboardProfile.hashIdentifier(peer.uuidString),
              NiuKqiCredentialVault.shared.current(for: peer) == credentials else { return nil }
        return key
    }
    func photoReceiptKey(_ binding: NiuLiveVehicleConnectionContext) -> String {
        NiuPhotoCapability.receiptKey(vehicle: credentials.normalizedMac, binding: binding)
    }

    func photoRefusal(_ binding: NiuLiveVehicleConnectionContext) -> String? {
        guard binding.peerIdentifier == peer,
              binding.connectionGeneration == authorizedConnectionGeneration else { return NiuPhotoCapability.changed }
        return NiuPhotoCapability.refusal(vehicle: NiuKqiCredentialVault.shared.boundPhotoVehicle(),
                                          authorized: credentials, binding: binding,
                                          hasV20SessionKey: NiuWindPhotoChannel.isValidSessionKey(photoKey))
    }

    func invalidatePhotoContinuity() {
        photoLiveContinuity.invalidate()
    }

    func invalidateHotspotContinuity() {
        hotspotGrantContinuity.invalidate()
    }

    /// Continuous live photos reuse one successful full validation for the exact
    /// active stream and unchanged vault revision, avoiding per-frame Keychain reads.
    func livePhotoRefusal(_ binding: NiuLiveVehicleConnectionContext,
                          livePhotoID: UUID?,
                          singleFrame: Bool,
                          protectedDataAvailable: Bool) -> String? {
        guard binding.peerIdentifier == peer,
              binding.connectionGeneration == authorizedConnectionGeneration else {
            photoLiveContinuity.invalidate()
            return NiuPhotoCapability.changed
        }
        return photoLiveContinuity.refusal(
            livePhotoID: livePhotoID,
            singleFrame: singleFrame,
            binding: binding,
            protectedDataAvailable: protectedDataAvailable,
            authorized: credentials,
            hasV20SessionKey: NiuWindPhotoChannel.isValidSessionKey(photoKey),
            currentRevision: { NiuKqiCredentialVault.shared.validationRevision() },
            loadSnapshot: { NiuKqiCredentialVault.shared.credentialSnapshot() })
    }

    /// Read-only proof for the active continuous stream's version-mismatch guard.
    func hasLivePhotoContinuityProof(livePhotoID: UUID?,
                                     binding: NiuLiveVehicleConnectionContext,
                                     protectedDataAvailable: Bool) -> Bool {
        guard binding.peerIdentifier == peer,
              binding.connectionGeneration > 0,
              authorizedConnectionGeneration == binding.connectionGeneration else { return false }
        let vehicle = credentials.vehicleLabel ?? credentials.bleName ?? credentials.maskedMac
        guard !vehicle.isEmpty else { return false }
        return photoLiveContinuity.hasReusableStamp(
            livePhotoID: livePhotoID,
            binding: binding,
            protectedDataAvailable: protectedDataAvailable,
            currentRevision: { NiuKqiCredentialVault.shared.validationRevision() })
    }

    func photoDiagnostic(_ binding: NiuLiveVehicleConnectionContext, refusal: String?) -> String {
        NiuPhotoCapability.diagnostic(ticket: credentials, binding: binding, refusal: refusal)
    }

    func photoChannel(_ binding: NiuLiveVehicleConnectionContext, mtu: Int) -> NiuWindPhotoChannel? {
        guard controller?.windPhotoEnabled == true, photoRefusal(binding) == nil else { return nil }
        if binding.protocolVersion == 21 {
            // v2.1 uses plain frames and strict ACKs; no legacy v20 AES key.
            return NiuWindPhotoChannel(context: binding, mtu: mtu, key: "",
                                       canBus: credentials.projectionFeatures?["can_bus"])
        }
        guard let photoKey else { return nil }
        return NiuWindPhotoChannel(context: binding, mtu: mtu, key: photoKey,
                                   canBus: credentials.projectionFeatures?["can_bus"])
    }

    private let credentials: NiuKqiCredentials
    private weak var controller: NiuBluetoothViewController?
    private let generation: UInt64
    private var activeIdentity: NiuVehicleAuthorizationIdentity?
    /// Cancellation is scoped to one attempt. A timeout therefore cancels only
    /// that attempt, and the engine's bounded retry can still run.
    private let peer: UUID
    private var cancelledIdentities: Set<NiuVehicleAuthorizationIdentity> = []

    init(credentials: NiuKqiCredentials,
         controller: NiuBluetoothViewController,
         peer: UUID,
         generation: UInt64) {
        self.peer = peer
        self.credentials = credentials
        self.controller = controller
        self.generation = generation
    }

    func beginAuthorization(_ request: NiuVehicleAuthorizationRequest,
                            respond: @escaping (NiuVehicleAuthorizationResponse) -> Void) {
        guard request.identity.connectionGeneration == generation,
              !cancelledIdentities.contains(request.identity),
              let controller else { return }
        photoLiveContinuity.invalidate()
        hotspotGrantContinuity.invalidate()
        hotspotAdapterID = nil
        photoKey = nil
        activeIdentity = request.identity
        controller.authenticateKqi(credentials) { [weak self] result in
            guard let self, self.activeIdentity == request.identity else { return }
            self.activeIdentity = nil
            let reply: NiuVehicleAuthorizationReply
            switch result {
            case .authorized(let sessionKey):
                switch NiuKqiCredentialVault.shared.bind(self.peer, matching: self.credentials) {
                case .bound, .alreadyBound:
                    self.photoKey = self.credentials.protocolVersion == 10 ? self.credentials.bleAes : sessionKey
                    self.authorizedConnectionGeneration = self.generation
                    reply = .granted
                case .failed(let failure):
                    self.authorizedConnectionGeneration = nil
                    reply = .deniedLocally(failure)
                }
            case .rejected:
                self.authorizedConnectionGeneration = nil
                reply = .denied
            case .failed:
                self.authorizedConnectionGeneration = nil
                reply = .transientFailure
            }
            respond(NiuVehicleAuthorizationResponse(identity: request.identity, reply: reply))
        }
    }

    func cancelAuthorization(_ identity: NiuVehicleAuthorizationIdentity) {
        photoLiveContinuity.invalidate()
        hotspotGrantContinuity.invalidate()
        hotspotAdapterID = nil
        let cancelledActive = activeIdentity == identity
        if cancelledActive { activeIdentity = nil }
        if cancelledActive { controller?.cancelActiveKqiAuthentication() }
        if cancelledIdentities.count >= 16,
           let oldest = cancelledIdentities.first {
            cancelledIdentities.remove(oldest)
        }
        cancelledIdentities.insert(identity)
        photoKey = nil
        authorizedConnectionGeneration = nil
    }
}
