import AppKit

@MainActor final class ConnectionForm: NSView {
    private static let historyKey = "SPICERecentAddresses"
    let address = NSComboBox()
    let password = NSSecureTextField()
    let status = NSTextField(wrappingLabelWithString: "")
    private let heading = NSTextField(labelWithString: String(localized: "SPICE Connection"))
    private let fields = NSStackView()
    var onOpenFile: (() -> Void)?
    var onConnect: ((String, String) -> Void)?

    init() {
        super.init(frame: .zero)
        heading.font = .systemFont(ofSize: 22, weight: .semibold)
        status.textColor = .secondaryLabelColor
        status.maximumNumberOfLines = 0
        status.isHidden = true

        let addressLabel = NSTextField(labelWithString: String(localized: "SPICE Address"))
        address.placeholderString = "spice://host.example.org:5900"
        address.setAccessibilityLabel(addressLabel.stringValue)
        address.numberOfVisibleItems = 5
        address.completes = false
        reloadHistory()
        let passwordLabel = NSTextField(labelWithString: String(localized: "Password (Optional)"))
        password.setAccessibilityLabel(passwordLabel.stringValue)
        password.target = self
        password.action = #selector(connect)

        let hint = NSTextField(wrappingLabelWithString: String(localized: "Manual spice:// connections are unencrypted. You can also open a .vv file."))
        hint.textColor = .secondaryLabelColor
        hint.font = .systemFont(ofSize: 12)

        let fileButton = NSButton(title: String(localized: "Open .vv File…"), target: self, action: #selector(openFile))
        let connectButton = NSButton(title: String(localized: "Connect"), target: self, action: #selector(connect))
        connectButton.keyEquivalent = "\r"
        let actions = NSStackView()
        actions.distribution = .gravityAreas
        actions.setViews([fileButton], in: .leading)
        actions.setViews([connectButton], in: .trailing)

        fields.orientation = .vertical
        fields.alignment = .leading
        fields.spacing = 8
        for view in [addressLabel, address, passwordLabel, password, hint, actions] { fields.addArrangedSubview(view) }

        let stack = NSStackView(views: [heading, status, fields])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.widthAnchor.constraint(equalToConstant: 360),
            heading.widthAnchor.constraint(equalTo: stack.widthAnchor),
            status.widthAnchor.constraint(equalTo: stack.widthAnchor),
            fields.widthAnchor.constraint(equalTo: stack.widthAnchor),
            address.widthAnchor.constraint(equalTo: fields.widthAnchor),
            password.widthAnchor.constraint(equalTo: fields.widthAnchor),
            hint.widthAnchor.constraint(equalTo: fields.widthAnchor),
            actions.widthAnchor.constraint(equalTo: fields.widthAnchor),
        ])
    }

    required init?(coder: NSCoder) { nil }

    func showStatus(_ message: String?, connecting: Bool = false) {
        heading.alignment = connecting ? .center : .natural
        status.alignment = connecting ? .center : .natural
        status.stringValue = message ?? ""
        status.isHidden = message == nil
        fields.isHidden = connecting
    }

    func remember(_ endpoint: String) {
        var history = UserDefaults.standard.stringArray(forKey: Self.historyKey) ?? []
        history.removeAll { $0 == endpoint }
        history.insert(endpoint, at: 0)
        UserDefaults.standard.set(Array(history.prefix(5)), forKey: Self.historyKey)
        reloadHistory()
    }

    private func reloadHistory() {
        let selected = address.stringValue
        address.removeAllItems()
        address.addItems(withObjectValues: UserDefaults.standard.stringArray(forKey: Self.historyKey) ?? [])
        address.stringValue = selected
    }

    @objc private func openFile() { onOpenFile?() }

    @objc private func connect() {
        let value = password.stringValue
        password.stringValue = ""
        onConnect?(address.stringValue, value)
    }
}
