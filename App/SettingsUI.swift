import UIKit

/// A pull-down choice with the subset of the UISegmentedControl API the app uses, so a setting can
/// switch from segments to a menu without touching the code that reads it.
final class ChoiceMenu: UIControl {
    struct Group {
        let title: String
        let indices: [Int]
        /// Extra entries shown after the group's choices. They never change the selected index.
        var shortcuts: [Shortcut] = []
    }
    struct Shortcut {
        let title: String
        let run: () -> Void
    }
    /// Groups reference the original flat indices, preserving callers and saved selections.
    var leadingGroups: [Group] = [] { didSet { refresh() } }
    var groups: [Group] = [] { didSet { refresh() } }
    private var items: [String]
    private let wrapsTitle: Bool
    private var accessoryWidthLimit: CGFloat = .greatestFiniteMagnitude
    private var disabledItems = Set<Int>()
    /// Menu-only titles per index; the button and callers keep reading `items`.
    private var menuTitles: [Int: String] = [:]
    private let button = UIButton(type: .system)
    var selectedSegmentIndex: Int = 0 { didSet { refresh() } }
    /// Position pickers can reapply the selected corner after a free drag.
    var reappliesSelection = false
    var numberOfSegments: Int { items.count }
    var selectedTitle: String { items.indices.contains(selectedSegmentIndex) ? items[selectedSegmentIndex] : "" }

    init(items: [String], wrapsTitle: Bool = false) {
        self.items = items
        self.wrapsTitle = wrapsTitle
        super.init(frame: .zero)
        var configuration = UIButton.Configuration.plain()
        configuration.image = UIImage(systemName: "chevron.up.chevron.down",
                                      withConfiguration: UIImage.SymbolConfiguration(textStyle: .footnote, scale: .small))
        configuration.imagePlacement = .trailing; configuration.imagePadding = 4
        configuration.titleLineBreakMode = wrapsTitle ? .byWordWrapping : .byTruncatingTail
        if wrapsTitle { configuration.titleAlignment = .trailing }
        configuration.baseForegroundColor = .secondaryLabel
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 6, bottom: 6, trailing: 0)
        button.configuration = configuration
        button.titleLabel?.numberOfLines = wrapsTitle ? 2 : 1
        if wrapsTitle { button.contentHorizontalAlignment = .trailing }
        button.showsMenuAsPrimaryAction = true
        button.translatesAutoresizingMaskIntoConstraints = false
        addSubview(button)
        NSLayoutConstraint.activate([button.leadingAnchor.constraint(equalTo: leadingAnchor), button.trailingAnchor.constraint(equalTo: trailingAnchor),
                                     button.topAnchor.constraint(equalTo: topAnchor), button.bottomAnchor.constraint(equalTo: bottomAnchor)])
        refresh()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func replaceItems(_ titles: [String]) {
        items = titles
        refresh()
    }

    func setTitle(_ title: String?, forSegmentAt index: Int) {
        guard items.indices.contains(index) else { return }
        items[index] = title ?? ""; refresh()
    }
    /// Changes only the pull-down label; `selectedTitle`, saved output and callers stay unchanged.
    func setMenuTitle(_ title: String?, forSegmentAt index: Int) {
        guard items.indices.contains(index) else { return }
        menuTitles[index] = (title?.isEmpty ?? true) ? nil : title
        refresh()
    }
    func setEnabled(_ enabled: Bool, forSegmentAt index: Int) {
        if enabled { disabledItems.remove(index) } else { disabledItems.insert(index) }
        refresh()
    }
    override var isEnabled: Bool { didSet { button.isEnabled = isEnabled } }
    override var intrinsicContentSize: CGSize {
        let measured = button.intrinsicContentSize
        guard let configuration = button.configuration else { return measured }
        let font = button.titleLabel?.font ?? .preferredFont(forTextStyle: .body)
        let titleWidth = (selectedTitle as NSString).size(withAttributes: [.font: font]).width
        let insets = configuration.contentInsets
        let imageWidth = configuration.image.map { $0.size.width + configuration.imagePadding } ?? 0
        let width = ceil(titleWidth + insets.leading + insets.trailing + imageWidth + 2)
        let naturalWidth = max(measured.width, width)
        guard wrapsTitle else { return CGSize(width: naturalWidth, height: measured.height) }
        let lineCount: CGFloat = width > accessoryWidthLimit ? 2 : 1
        let height = ceil(font.lineHeight * lineCount + insets.top + insets.bottom)
        return CGSize(width: min(naturalWidth, accessoryWidthLimit), height: lineCount == 1 ? min(height, measured.height) : height)
    }
    override func sizeThatFits(_ size: CGSize) -> CGSize { intrinsicContentSize }

    func fitAccessory(tableWidth: CGFloat, title: String, hasIcon: Bool) {
        guard wrapsTitle, tableWidth > 0 else { return }
        let font = UIFont.preferredFont(forTextStyle: .body)
        let titleWidth = ceil((title as NSString).size(withAttributes: [.font: font]).width)
        // Leave room for the grouped table insets, cell margins and the leading icon.
        let reservedWidth = titleWidth + (hasIcon ? 42 : 0) + 114
        accessoryWidthLimit = max(44, tableWidth - reservedWidth)
        invalidateIntrinsicContentSize()
    }

    private func refresh() {
        button.configuration?.title = selectedTitle
        func action(_ index: Int) -> UIAction {
            UIAction(title: menuTitles[index] ?? items[index], attributes: disabledItems.contains(index) ? .disabled : [],
                     state: index == selectedSegmentIndex ? .on : .off) { [weak self] _ in
                guard let self, self.reappliesSelection || self.selectedSegmentIndex != index else { return }
                self.selectedSegmentIndex = index
                self.sendActions(for: .valueChanged)
            }
        }
        func groupMenu(_ group: Group) -> UIMenu? {
            let indices = group.indices.filter { items.indices.contains($0) }
            let shortcuts = group.shortcuts.map { shortcut in
                UIAction(title: shortcut.title) { _ in shortcut.run() }
            }
            guard !indices.isEmpty || !shortcuts.isEmpty else { return nil }
            return UIMenu(title: group.title,
                          image: indices.contains(selectedSegmentIndex) ? UIImage(systemName: "checkmark") : nil,
                          options: group.title.isEmpty ? .displayInline : [],
                          children: indices.map(action) + shortcuts)
        }
        let grouped = Set((groups + leadingGroups).flatMap(\.indices))
        var children: [UIMenuElement] = items.indices.filter { !grouped.contains($0) }.map(action)
        children.append(contentsOf: groups.compactMap(groupMenu))
        let leading: [UIMenuElement] = leadingGroups.flatMap { group -> [UIMenuElement] in
            if group.title.isEmpty { return group.indices.filter { items.indices.contains($0) }.map(action) }
            return groupMenu(group).map { [$0] } ?? []
        }
        if !leading.isEmpty { children.insert(UIMenu(title: "", options: .displayInline, children: leading), at: 0) }
        button.menu = UIMenu(children: children)
        invalidateIntrinsicContentSize()
        // As a table accessory view the frame is not managed by Auto Layout.
        if let superview { frame.size = intrinsicContentSize; superview.setNeedsLayout() }
    }
}

/// A status line whose text changes while a settings page is open; the page re-measures its row.
final class StatusLabel: UILabel {
    static let didChange = Notification.Name("CarWithinStatusLabelDidChange")
    override var text: String? {
        didSet { if text != oldValue { NotificationCenter.default.post(name: Self.didChange, object: self) } }
    }
}

/// Rounded, colored icon tiles in the style of the iOS Settings app.
enum SettingsIcon {
    private static var cache: [String: UIImage] = [:]
    private static let tileSize = CGSize(width: 29, height: 29)
    private static let tileCornerRadius: CGFloat = 7
    static func image(_ symbol: String, _ color: UIColor) -> UIImage {
        let key = "\(symbol)|\(color.description)"
        if let cached = cache[key] { return cached }
        let size = Self.tileSize
        let image = UIGraphicsImageRenderer(size: size).image { _ in
            color.setFill()
            UIBezierPath(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: Self.tileCornerRadius).fill()
            if symbol == "niu.phone-hotspot" {
                UIColor.white.setStroke()
                UIColor.white.setFill()
                let center = CGPoint(x: 14.5, y: 14.5)
                for radius: CGFloat in [4.7, 8.2, 11.7] {
                    let ring = UIBezierPath(arcCenter: center, radius: radius,
                                            startAngle: .pi * 2 / 3, endAngle: .pi * 7 / 3, clockwise: true)
                    ring.lineWidth = 1.8
                    ring.lineCapStyle = .round
                    ring.stroke()
                }
                UIBezierPath(ovalIn: CGRect(x: 12.7, y: 12.7, width: 3.6, height: 3.6)).fill()
                return
            }
            let configuration = UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold)
            if let glyph = UIImage(systemName: symbol, withConfiguration: configuration)?.withTintColor(.white, renderingMode: .alwaysOriginal) {
                let fitted = glyph.size.width > 22 ? CGSize(width: 22, height: glyph.size.height * 22 / glyph.size.width) : glyph.size
                glyph.draw(in: CGRect(x: (size.width - fitted.width) / 2, y: (size.height - fitted.height) / 2, width: fitted.width, height: fitted.height))
            }
        }
        cache[key] = image
        return image
    }

    /// Preserves the original colors while fitting a supplied image into the standard 29 pt tile.
    static func preview(_ image: UIImage) -> UIImage {
        let size = Self.tileSize
        let rendered = UIGraphicsImageRenderer(size: size).image { _ in
            UIBezierPath(roundedRect: CGRect(origin: .zero, size: size),
                         cornerRadius: Self.tileCornerRadius).addClip()
            let sourceSize = image.size
            guard sourceSize.width > 0, sourceSize.height > 0 else { return }
            let scale = max(size.width / sourceSize.width, size.height / sourceSize.height)
            let drawSize = CGSize(width: sourceSize.width * scale, height: sourceSize.height * scale)
            image.draw(in: CGRect(x: (size.width - drawSize.width) / 2,
                                  y: (size.height - drawSize.height) / 2,
                                  width: drawSize.width, height: drawSize.height))
        }
        return rendered.withRenderingMode(.alwaysOriginal)
    }
}

struct SettingsRow {
    enum Kind {
        /// Opens another page.
        case page(() -> UIViewController)
        /// A switch, choice menu or other small control at the trailing edge.
        case control(UIView)
        /// A tappable row.
        case action(() -> Void)
        /// A full-width custom view (text field row, status text, log).
        case view(UIView)
        /// Read-only title and value.
        case info
    }
    var title: String
    var icon: (symbol: String, color: UIColor)?
    var detail: (() -> String?)?
    var kind: Kind
    var destructive = false
    var opensExternalLink = false
    var checked: (() -> Bool)?
    var onDelete: (() -> Void)?
    var onShare: (() -> Void)? = nil
    var onRename: (() -> Void)? = nil
    var editOnHold: (() -> Void)? = nil
    var subtitle: (() -> String?)?
    var leadingImage: UIImage? = nil

    static func page(_ title: String, icon: (String, UIColor)? = nil, detail: (() -> String?)? = nil, _ make: @escaping () -> UIViewController) -> Self {
        SettingsRow(title: title, icon: icon, detail: detail, kind: .page(make))
    }
    static func control(_ title: String, icon: (String, UIColor)? = nil, _ control: UIView) -> Self {
        SettingsRow(title: title, icon: icon, kind: .control(control))
    }
    static func action(_ title: String, icon: (String, UIColor)? = nil, destructive: Bool = false, detail: (() -> String?)? = nil,
                       _ run: @escaping () -> Void) -> Self {
        SettingsRow(title: title, icon: icon, detail: detail, kind: .action(run), destructive: destructive)
    }
    static func externalLink(_ title: String, icon: (String, UIColor), detail: String? = nil, _ open: @escaping () -> Void) -> Self {
        SettingsRow(title: title, icon: icon, detail: { detail }, kind: .action(open), opensExternalLink: true)
    }
    static func view(_ view: UIView) -> Self { SettingsRow(title: "", kind: .view(view)) }
    static func info(_ title: String, _ value: String, icon: (String, UIColor)? = nil) -> Self {
        SettingsRow(title: title, icon: icon, detail: { value }, kind: .info)
    }

    static func guide(_ title: String, icon: (String, UIColor), _ description: String) -> Self {
        SettingsRow(title: title, icon: icon, kind: .info, subtitle: { description })
    }

    /// "Title ............ [text field]" as a full-width row.
    static func field(_ title: String, _ field: UITextField, placeholder: String? = nil,
                      icon: (String, UIColor)? = nil) -> Self {
        let label = UILabel(); label.text = title
        label.setContentHuggingPriority(.required, for: .horizontal)
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        field.borderStyle = .none; field.textAlignment = .right; field.clearButtonMode = .whileEditing
        field.autocorrectionType = .no; field.autocapitalizationType = .none
        field.smartQuotesType = .no; field.smartDashesType = .no; field.spellCheckingType = .no
        field.accessibilityLabel = title
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        if let placeholder { field.placeholder = placeholder }
        field.textColor = .secondaryLabel
        let row: UIStackView
        if let icon {
            row = UIStackView(arrangedSubviews: [iconView(icon), label, field])
            row.alignment = .center
        } else {
            row = UIStackView(arrangedSubviews: [label, field])
        }
        row.spacing = 12
        row.heightAnchor.constraint(greaterThanOrEqualToConstant: 28).isActive = true
        return .view(row)
    }
    /// Secondary text shown as its own row (live status lines).
    static func note(_ text: String, icon: (String, UIColor)? = nil) -> Self {
        let label = UILabel()
        label.text = text
        label.numberOfLines = 0
        label.font = .preferredFont(forTextStyle: .footnote)
        label.textColor = .secondaryLabel
        return note(label, icon: icon)
    }

    static func note(_ label: UILabel, icon: (String, UIColor)? = nil) -> Self {
        label.font = .preferredFont(forTextStyle: .footnote); label.textColor = .secondaryLabel; label.numberOfLines = 0
        guard let icon else { return .view(label) }
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let row = UIStackView(arrangedSubviews: [iconView(icon), label])
        row.spacing = 12
        row.alignment = .center
        return .view(row)
    }

    /// 29 pt icon tile for custom view rows; never compressed, centered against the row content.
    private static func iconView(_ icon: (String, UIColor)) -> UIImageView {
        let view = UIImageView(image: SettingsIcon.image(icon.0, icon.1))
        view.contentMode = .center
        view.setContentHuggingPriority(.required, for: .horizontal)
        view.setContentCompressionResistancePriority(.required, for: .horizontal)
        return view
    }
}

struct SettingsSection {
    var header: String?
    var headerImage: String?
    var footer: String?
    var rows: [SettingsRow]
    init(_ header: String?, headerImage: String? = nil, footer: String? = nil, _ rows: [SettingsRow]) {
        self.headerImage = headerImage
        self.header = header; self.footer = footer; self.rows = rows
    }
    init(footer: String?, _ rows: [SettingsRow]) { self.init(nil, footer: footer, rows) }
    init(_ rows: [SettingsRow]) { self.init(nil, footer: nil, rows) }
}

/// One settings page. Sections are rebuilt each time the page appears, so details stay current.
final class SettingsPageController: UITableViewController, UIGestureRecognizerDelegate {
    private let build: () -> [SettingsSection]
    private var sections: [SettingsSection] = []
    private var cells: [IndexPath: UITableViewCell] = [:]
    private var reloadPending = false
    private var layoutPending = false
    var onAppear: (() -> Void)?
    var onLeave: (() -> Void)?

    init(title: String, build: @escaping () -> [SettingsSection]) {
        self.build = build
        super.init(style: .insetGrouped)
        self.title = title
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidLoad() {
        super.viewDidLoad()
        let hold = UILongPressGestureRecognizer(target: self, action: #selector(editHeldRow(_:)))
        hold.delegate = self
        tableView.addGestureRecognizer(hold)
        tableView.keyboardDismissMode = .interactive
        navigationItem.largeTitleDisplayMode = .never
        NotificationCenter.default.addObserver(self, selector: #selector(statusChanged(_:)), name: StatusLabel.didChange, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(editingEnded(_:)), name: UITextField.textDidEndEditingNotification, object: nil)
    }
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        reload()
        onAppear?()
    }
    override func viewWillDisappear(_ animated: Bool) {
        view.endEditing(true)
        super.viewWillDisappear(animated)
    }
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        onLeave?()
    }
    func reload() {
        // Reparenting shared fields mid-edit interrupts the cursor and marked text (e.g. Pinyin).
        guard !containsEditingField(tableView) else { reloadPending = true; return }
        reloadPending = false
        sections = build(); cells.removeAll()
        tableView.reloadData()
    }
    private func containsEditingField(_ view: UIView) -> Bool {
        if let field = view as? UITextField, field.isFirstResponder { return true }
        return view.subviews.contains { containsEditingField($0) }
    }
    @objc private func editingEnded(_ note: Notification) {
        guard let field = note.object as? UITextField, field.isDescendant(of: tableView) else { return }
        // Wait for focus to move to the next field before deciding whether it is safe to rebuild.
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.containsEditingField(self.tableView) else { return }
            if self.reloadPending { self.reload() }
            if self.layoutPending {
                self.layoutPending = false
                UIView.performWithoutAnimation { self.tableView.performBatchUpdates(nil) }
            }
        }
    }
    func refreshDetails() {
        for indexPath in tableView.indexPathsForVisibleRows ?? [] {
            let row = sections[indexPath.section].rows[indexPath.row]
            guard let detail = row.subtitle ?? row.detail,
                  let cell = tableView.cellForRow(at: indexPath),
                  var content = cell.contentConfiguration as? UIListContentConfiguration else { continue }
            let updated = detail()
            guard content.secondaryText != updated else { continue }
            content.secondaryText = updated
            cell.contentConfiguration = content
        }
    }
    @objc private func statusChanged(_ note: Notification) {
        guard let label = note.object as? UIView, label.isDescendant(of: tableView) else { return }
        guard !containsEditingField(tableView) else { layoutPending = true; return }
        UIView.performWithoutAnimation { tableView.performBatchUpdates(nil) }
    }

    override func numberOfSections(in tableView: UITableView) -> Int { sections.count }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { sections[section].rows.count }
    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? { sections[section].header }
    override func tableView(_ tableView: UITableView, viewForHeaderInSection section: Int) -> UIView? {
        guard let name = sections[section].headerImage, let image = UIImage(named: name) else { return nil }
        let header = UITableViewHeaderFooterView(reuseIdentifier: nil)
        var config = UIListContentConfiguration.groupedHeader()
        config.text = sections[section].header
        config.image = image
        config.imageProperties.tintColor = .secondaryLabel
        config.imageProperties.maximumSize = CGSize(width: 27, height: 18)
        config.imageToTextPadding = 8
        header.contentConfiguration = config
        return header
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? { sections[section].footer }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        if let cell = cells[indexPath] { return cell }
        // Controls are shared objects owned by the main screen, so cells are never reused.
        let row = sections[indexPath.section].rows[indexPath.row]
        let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
        cell.selectionStyle = .none
        if case .view(let custom) = row.kind {
            custom.removeFromSuperview()
            custom.translatesAutoresizingMaskIntoConstraints = false
            cell.contentView.addSubview(custom)
            let margins = cell.contentView.layoutMarginsGuide
            NSLayoutConstraint.activate([custom.leadingAnchor.constraint(equalTo: margins.leadingAnchor),
                custom.trailingAnchor.constraint(equalTo: margins.trailingAnchor),
                custom.topAnchor.constraint(equalTo: margins.topAnchor), custom.bottomAnchor.constraint(equalTo: margins.bottomAnchor)])
        } else {
            let subtitle = row.subtitle?()
            var content = subtitle == nil ? UIListContentConfiguration.valueCell() : UIListContentConfiguration.subtitleCell()
            content.text = row.title
            content.secondaryText = subtitle ?? row.detail?()
            if subtitle != nil {
                content.secondaryTextProperties.color = .secondaryLabel
                content.secondaryTextProperties.numberOfLines = 0
            }
            if let leadingImage = row.leadingImage {
                content.image = leadingImage
            } else if let icon = row.icon {
                if icon.symbol.hasPrefix("niu_"), let vehicle = UIImage(named: icon.symbol) {
                    content.image = vehicle
                    content.imageProperties.tintColor = icon.color
                    content.imageProperties.maximumSize = CGSize(width: 32, height: 22)
                    content.imageToTextPadding = 12
                } else {
                    content.image = SettingsIcon.image(icon.symbol, icon.color)
                }
            }
            if row.destructive { content.textProperties.color = .systemRed }
            switch row.kind {
            case .page:
                cell.accessoryType = .disclosureIndicator; cell.selectionStyle = .default
            case .control(let control):
                control.removeFromSuperview()
                (control as? ChoiceMenu)?.fitAccessory(tableWidth: tableView.bounds.width, title: row.title, hasIcon: row.icon != nil)
                control.translatesAutoresizingMaskIntoConstraints = true
                control.sizeToFit()
                cell.accessoryView = control
            case .action:
                cell.selectionStyle = .default
                if row.opensExternalLink {
                    let indicator = UIImageView(image: UIImage(systemName: "arrow.up.right"))
                    indicator.tintColor = .secondaryLabel
                    indicator.sizeToFit()
                    cell.accessoryView = indicator
                    cell.accessibilityHint = CWL("打开外部链接")
                }
                if !row.destructive, row.icon == nil, row.checked == nil { content.textProperties.color = .tintColor }
            case .view, .info:
                break
            }
            if let checked = row.checked { cell.accessoryType = checked() ? .checkmark : .none }
            cell.contentConfiguration = content
        }
        cells[indexPath] = cell
        return cell
    }

    private func editAction(at point: CGPoint) -> (() -> Void)? {
        guard let path = tableView.indexPathForRow(at: point),
              sections.indices.contains(path.section),
              sections[path.section].rows.indices.contains(path.row) else { return nil }
        return sections[path.section].rows[path.row].editOnHold
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        editAction(at: touch.location(in: tableView)) != nil
    }

    @objc private func editHeldRow(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began, let edit = editAction(at: gesture.location(in: tableView)) else { return }
        view.endEditing(true)
        edit()
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        let row = sections[indexPath.section].rows[indexPath.row]
        switch row.kind {
        case .page(let make):
            view.endEditing(true)
            navigationController?.pushViewController(make(), animated: true)
        case .action(let run):
            view.endEditing(true)
            run()
            if row.checked != nil || row.detail != nil { reload() }
        default: break
        }
    }

    private func presentDeleteConfirmation(title: String, delete: @escaping () -> Void,
                                           completion: @escaping (Bool) -> Void) {
        let confirmation = UIAlertController(title: CWL("删除“{1}”？", [String(describing: title)]),
                                             message: CWL("删除后无法撤销。"), preferredStyle: .alert)
        confirmation.addAction(UIAlertAction(title: CWL("取消"), style: .cancel) { _ in completion(false) })
        confirmation.addAction(UIAlertAction(title: CWL("删除"), style: .destructive) { [weak self] _ in
            delete()
            self?.reload()
            completion(true)
        })
        present(confirmation, animated: true)
    }

    override func tableView(_ tableView: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        let row = sections[indexPath.section].rows[indexPath.row]
        var actions: [UIContextualAction] = []
        if let edit = row.editOnHold {
            let action = UIContextualAction(style: .normal, title: CWL("编辑")) { _, _, done in
                done(true)
                DispatchQueue.main.async(execute: edit)
            }
            action.backgroundColor = .systemBlue
            actions.append(action)
        }
        if let share = row.onShare {
            let action = UIContextualAction(style: .normal, title: CWL("分享")) { _, _, done in
                share()
                done(true)
            }
            action.backgroundColor = .systemBlue
            actions.append(action)
        }
        if let rename = row.onRename {
            let action = UIContextualAction(style: .normal, title: CWL("改名")) { _, _, done in
                rename()
                done(true)
            }
            action.backgroundColor = .systemOrange
            actions.append(action)
        }
        if let delete = row.onDelete {
            let action = UIContextualAction(style: .destructive, title: CWL("删除")) { [weak self] _, _, done in
                guard let self else { done(false); return }
                self.presentDeleteConfirmation(title: row.title, delete: delete, completion: done)
            }
            actions.append(action)
        }
        guard !actions.isEmpty else { return nil }
        let configuration = UISwipeActionsConfiguration(actions: actions)
        configuration.performsFirstActionWithFullSwipe = false
        return configuration
    }

    override func tableView(_ tableView: UITableView, contextMenuConfigurationForRowAt indexPath: IndexPath,
                            point: CGPoint) -> UIContextMenuConfiguration? {
        let row = sections[indexPath.section].rows[indexPath.row]
        if row.editOnHold != nil { return nil }
        var children: [UIMenuElement] = []
        if let share = row.onShare {
            children.append(UIAction(title: CWL("分享"), image: UIImage(systemName: "square.and.arrow.up")) { _ in
                DispatchQueue.main.async(execute: share)
            })
        }
        if let rename = row.onRename {
            children.append(UIAction(title: CWL("编辑名称"), image: UIImage(systemName: "pencil")) { _ in
                DispatchQueue.main.async(execute: rename)
            })
        }
        if let delete = row.onDelete {
            let title = row.title
            children.append(UIAction(title: CWL("删除"), image: UIImage(systemName: "trash"), attributes: .destructive) { [weak self] _ in
                guard let self else { return }
                DispatchQueue.main.async {
                    self.presentDeleteConfirmation(title: title, delete: delete, completion: { _ in })
                }
            })
        }
        guard !children.isEmpty else { return nil }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in
            UIMenu(children: children)
        }
    }
}
