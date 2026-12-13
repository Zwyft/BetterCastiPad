#if canImport(UIKit)
import UIKit

/// Settings for iOS 14.
///
/// `SettingsView` is SwiftUI and needs iOS 15. On iOS 14 the first frame crashes inside
/// SwiftUI itself, so those devices get the same controls in plain UIKit and the gear menu
/// is not a dead end there. iOS 15 and newer keep the SwiftUI screen.
final class LegacySettingsViewController: UIViewController {

    private weak var connect: ViewController?
    /// Called when the screen should go away. Set when it is shown as a child panel;
    /// without it the screen dismisses itself.
    var onClose: (() -> Void)?
    private let scroll = UIScrollView()
    private let stack = UIStackView()

    init(connect: ViewController) {
        self.connect = connect
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = .dark
        view.backgroundColor = .systemBackground

        let header = makeHeader()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(header)
        view.addSubview(scroll)

        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            header.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: header.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])

        stack.axis = .vertical
        stack.spacing = 22
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: scroll.topAnchor, constant: 16),
            stack.bottomAnchor.constraint(equalTo: scroll.bottomAnchor, constant: -24),
            stack.leadingAnchor.constraint(equalTo: scroll.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: scroll.trailingAnchor, constant: -20),
            stack.widthAnchor.constraint(equalTo: scroll.widthAnchor, constant: -40),
        ])

        buildSections()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        NSLog("BetterCast LegacySettings: %@", geometryText())
    }

    /// Shown under the title while the iOS 14 layout is being fixed, so the real
    /// geometry is visible on the device instead of guessed at.
    private func geometryText() -> String {
        let win = view.window
        return "view \(Int(view.bounds.width))x\(Int(view.bounds.height)) win \(Int(win?.bounds.width ?? 0))x\(Int(win?.bounds.height ?? 0)) scene \(win?.windowScene?.interfaceOrientation.rawValue ?? -1) screen \(Int(UIScreen.main.bounds.width))x\(Int(UIScreen.main.bounds.height))"
    }

    // MARK: - Header

    private func makeHeader() -> UIView {
        let title = UILabel()
        title.text = "Settings"
        title.font = .systemFont(ofSize: 22, weight: .bold)
        title.translatesAutoresizingMaskIntoConstraints = false

        let geometryLabel = UILabel()
        geometryLabel.font = .systemFont(ofSize: 10)
        geometryLabel.textColor = .secondaryLabel
        geometryLabel.text = geometryText()
        geometryLabel.translatesAutoresizingMaskIntoConstraints = false

        let done = UIButton(type: .system)
        done.setTitle("Done", for: .normal)
        done.titleLabel?.font = .systemFont(ofSize: 17, weight: .semibold)
        done.addTarget(self, action: #selector(closeTapped), for: .touchUpInside)
        done.translatesAutoresizingMaskIntoConstraints = false

        let header = UIView()
        header.addSubview(title)
        header.addSubview(geometryLabel)
        header.addSubview(done)
        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 20),
            title.centerYAnchor.constraint(equalTo: header.centerYAnchor, constant: -7),
            geometryLabel.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            geometryLabel.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 1),
            done.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -20),
            done.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            header.heightAnchor.constraint(equalToConstant: 56),
        ])
        return header
    }

    // MARK: - Content

    private func buildSections() {
        stack.addArrangedSubview(sectionTitle("DEVICE"))
        let name = UITextField()
        name.text = connect?.currentDeviceName
        name.placeholder = "Device name"
        name.borderStyle = .roundedRect
        name.autocapitalizationType = .words
        name.autocorrectionType = .no
        name.returnKeyType = .done
        name.delegate = self
        name.addTarget(self, action: #selector(deviceNameChanged(_:)), for: .editingDidEndOnExit)
        stack.addArrangedSubview(card([name]))

        stack.addArrangedSubview(sectionTitle("DISPLAY"))
        let aspect = UISegmentedControl(items: ["Fill", "Fit"])
        aspect.selectedSegmentIndex = (connect?.currentAspectFill ?? true) ? 0 : 1
        aspect.addTarget(self, action: #selector(aspectChanged(_:)), for: .valueChanged)
        stack.addArrangedSubview(card([padded(row(title: "Aspect",
                                                 subtitle: "How the Mac display fits this screen.",
                                                 control: aspect))]))

        stack.addArrangedSubview(sectionTitle("INPUT"))
        let mode = UISegmentedControl(items: ["Touch", "Cursor"])
        mode.selectedSegmentIndex = (connect?.currentCursorMode ?? false) ? 1 : 0
        mode.addTarget(self, action: #selector(modeChanged(_:)), for: .valueChanged)
        stack.addArrangedSubview(card([padded(row(title: "Mode",
                                                 subtitle: "Touch maps taps directly. Cursor moves a trackpad-style pointer.",
                                                 control: mode))]))

        stack.addArrangedSubview(sectionTitle("AUDIO"))
        let audio = UISwitch()
        audio.isOn = connect?.currentAudioEnabled ?? false
        audio.addTarget(self, action: #selector(audioChanged(_:)), for: .valueChanged)
        stack.addArrangedSubview(card([padded(row(title: "Enable Audio",
                                                 subtitle: "Stream Mac audio to this device.",
                                                 control: audio))]))

        stack.addArrangedSubview(sectionTitle("CONNECTION"))
        stack.addArrangedSubview(card([
            actionRow(title: "Disconnect", tint: .systemOrange, action: #selector(disconnectTapped)),
        ]))

        stack.addArrangedSubview(sectionTitle("HELP"))
        stack.addArrangedSubview(card([
            actionRow(title: "Setup Guide", tint: .label, action: #selector(setupGuideTapped)),
            divider(),
            actionRow(title: "About BetterCast", tint: .label, action: #selector(aboutTapped)),
            divider(),
            actionRow(title: "Report an Issue", tint: .label, action: #selector(reportTapped)),
        ]))

        stack.addArrangedSubview(sectionTitle("ADVANCED"))
        stack.addArrangedSubview(card([
            actionRow(title: "Hide Settings Button", tint: .systemOrange, action: #selector(hideButtonTapped)),
        ]))

        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "?"
        let build = info["CFBundleVersion"] as? String ?? "?"
        let footer = UILabel()
        footer.text = "BetterCast Receiver · \(version) (\(build))"
        footer.font = .systemFont(ofSize: 11, weight: .medium)
        footer.textColor = .secondaryLabel
        footer.textAlignment = .center
        stack.addArrangedSubview(footer)
    }

    private func sectionTitle(_ text: String) -> UILabel {
        let label = UILabel()
        label.text = text
        label.font = .systemFont(ofSize: 11, weight: .semibold)
        label.textColor = .secondaryLabel
        return label
    }

    private func card(_ views: [UIView]) -> UIView {
        let box = UIView()
        box.backgroundColor = UIColor.secondarySystemBackground
        box.layer.cornerRadius = 16
        box.layer.cornerCurve = .continuous

        let inner = UIStackView(arrangedSubviews: views)
        inner.axis = .vertical
        inner.spacing = 0
        inner.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(inner)
        NSLayoutConstraint.activate([
            inner.topAnchor.constraint(equalTo: box.topAnchor, constant: 8),
            inner.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -8),
            inner.leadingAnchor.constraint(equalTo: box.leadingAnchor),
            inner.trailingAnchor.constraint(equalTo: box.trailingAnchor),
        ])
        return box
    }

    private func padded(_ view: UIView) -> UIView {
        let holder = UIView()
        view.translatesAutoresizingMaskIntoConstraints = false
        holder.addSubview(view)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: holder.topAnchor, constant: 8),
            view.bottomAnchor.constraint(equalTo: holder.bottomAnchor, constant: -8),
            view.leadingAnchor.constraint(equalTo: holder.leadingAnchor, constant: 14),
            view.trailingAnchor.constraint(equalTo: holder.trailingAnchor, constant: -14),
        ])
        return holder
    }

    private func row(title: String, subtitle: String, control: UIView) -> UIView {
        let titleLabel = UILabel()
        titleLabel.text = title
        titleLabel.font = .systemFont(ofSize: 16, weight: .semibold)

        let subtitleLabel = UILabel()
        subtitleLabel.text = subtitle
        subtitleLabel.font = .systemFont(ofSize: 12)
        subtitleLabel.textColor = .secondaryLabel
        subtitleLabel.numberOfLines = 0

        let text = UIStackView(arrangedSubviews: [titleLabel, subtitleLabel])
        text.axis = .vertical
        text.spacing = 2

        let row = UIStackView(arrangedSubviews: [text, control])
        row.axis = .horizontal
        row.spacing = 12
        row.alignment = .center
        return row
    }

    private func divider() -> UIView {
        let line = UIView()
        line.backgroundColor = .separator
        line.translatesAutoresizingMaskIntoConstraints = false
        line.heightAnchor.constraint(equalToConstant: 1).isActive = true
        return line
    }

    private func actionRow(title: String, tint: UIColor, action: Selector) -> UIView {
        let button = UIButton(type: .system)
        button.setTitle(title, for: .normal)
        button.setTitleColor(tint, for: .normal)
        button.titleLabel?.font = .systemFont(ofSize: 16, weight: .medium)
        button.contentHorizontalAlignment = .leading
        button.addTarget(self, action: action, for: .touchUpInside)
        return padded(button)
    }

    // MARK: - Actions

    @objc private func closeTapped() {
        if let onClose = onClose {
            onClose()
        } else {
            dismiss(animated: true)
        }
    }

    @objc private func deviceNameChanged(_ field: UITextField) {
        let name = (field.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        field.text = name
        connect?.commitDeviceName(name)
        field.resignFirstResponder()
    }

    @objc private func aspectChanged(_ control: UISegmentedControl) {
        connect?.applyAspectFill(control.selectedSegmentIndex == 0)
    }

    @objc private func modeChanged(_ control: UISegmentedControl) {
        connect?.applyCursorMode(control.selectedSegmentIndex == 1)
    }

    @objc private func audioChanged(_ control: UISwitch) {
        connect?.applyAudioEnabled(control.isOn)
    }

    @objc private func disconnectTapped() {
        connect?.disconnectAndRestore()
        closeTapped()
    }

    @objc private func setupGuideTapped() {
        // ViewController swaps the panel; it closes this screen itself.
        connect?.presentSetupGuide()
    }

    @objc private func aboutTapped() {
        if let url = URL(string: "https://bettercast.online") {
            UIApplication.shared.open(url)
        }
    }

    @objc private func reportTapped() {
        if let url = URL(string: "https://github.com/StephenLovino/BetterCast/issues") {
            UIApplication.shared.open(url)
        }
    }

    @objc private func hideButtonTapped() {
        connect?.hideSettingsButtonFromSibling()
        closeTapped()
    }
}

extension LegacySettingsViewController: UITextFieldDelegate {
    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        deviceNameChanged(textField)
        return true
    }
}

/// Setup guide for iOS 14, where there is no tab bar and the SwiftUI guide cannot draw.
final class LegacySetupGuideViewController: UIViewController {

    var onClose: (() -> Void)?

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = .dark
        view.backgroundColor = .systemBackground

        let title = UILabel()
        title.text = "Setup Guide"
        title.font = .systemFont(ofSize: 26, weight: .bold)
        title.numberOfLines = 0

        let steps = UILabel()
        steps.numberOfLines = 0
        steps.font = .systemFont(ofSize: 15)
        steps.textColor = .secondaryLabel
        steps.text = """
        1. Install BetterCast Sender on your Mac and open it.

        2. Connect to the same Wi-Fi network as this device.

        3. Pick this device in the Mac app. This screen turns into your extra display.
        """

        let download = UIButton(type: .system)
        download.setTitle("Download BetterCast Sender", for: .normal)
        download.titleLabel?.font = .systemFont(ofSize: 16, weight: .semibold)
        download.addTarget(self, action: #selector(downloadTapped), for: .touchUpInside)

        let done = UIButton(type: .system)
        done.setTitle("Done", for: .normal)
        done.titleLabel?.font = .systemFont(ofSize: 17, weight: .semibold)
        done.addTarget(self, action: #selector(closeTapped), for: .touchUpInside)

        let stack = UIStackView(arrangedSubviews: [title, steps, download, done])
        stack.axis = .vertical
        stack.spacing = 20
        stack.alignment = .fill
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 28),
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24),
        ])
    }

    @objc private func downloadTapped() {
        if let url = URL(string: "https://bettercast.online/#install") {
            UIApplication.shared.open(url)
        }
    }

    @objc private func closeTapped() {
        if let onClose = onClose {
            onClose()
        } else {
            dismiss(animated: true)
        }
    }
}
#endif
