import UIKit

/// Cell holding the period tab control (Trước điều trị / Tuần 4 / Tuần 8 / Tuần 12).
final class PeriodTabsCell: UITableViewCell {
    let control = UISegmentedControl(items: TimePoint.allCases.map { $0.label })
    var onChange: ((TimePoint) -> Void)?

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none
        control.translatesAutoresizingMaskIntoConstraints = false
        control.apportionsSegmentWidthsByContent = true
        control.setTitleTextAttributes([.font: UIFont.systemFont(ofSize: 12, weight: .medium)], for: .normal)
        control.addTarget(self, action: #selector(changed), for: .valueChanged)
        contentView.addSubview(control)
        NSLayoutConstraint.activate([
            control.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 8),
            control.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -8),
            control.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 16),
            control.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -16),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    @objc private func changed() {
        onChange?(TimePoint.allCases[control.selectedSegmentIndex])
    }
}

/// Thumbnail grid for one category in the selected period, with a trailing "+" tile.
final class PhotoGridCell: UITableViewCell {
    static let spacing: CGFloat = 8
    static let inset: CGFloat = 16

    var onTap: ((Int) -> Void)?
    var onDelete: ((PatientRecord) -> Void)?
    var onAdd: ((UIView) -> Void)?
    var uploading = false

    private var records: [PatientRecord] = []
    private var tiles: [UIView] = []

    static func columns(width: CGFloat) -> Int { max(3, Int((width - 2 * inset) / 110)) }

    static func tileSide(width: CGFloat) -> CGFloat {
        let cols = CGFloat(columns(width: width))
        return floor((width - 2 * inset - (cols - 1) * spacing) / cols)
    }

    static func height(count: Int, width: CGFloat) -> CGFloat {
        let items = count + 1
        let cols = columns(width: width)
        let rows = (items + cols - 1) / cols
        let side = tileSide(width: width)
        return inset * 2 + CGFloat(rows) * side + CGFloat(rows - 1) * spacing
    }

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none
    }
    required init?(coder: NSCoder) { fatalError() }

    func configure(records: [PatientRecord], uploading: Bool) {
        self.records = records
        self.uploading = uploading
        tiles.forEach { $0.removeFromSuperview() }
        tiles = []
        for (i, rec) in records.enumerated() {
            let b = UIButton(type: .custom)
            b.backgroundColor = .secondarySystemFill
            b.layer.cornerRadius = 8
            b.clipsToBounds = true
            b.imageView?.contentMode = .scaleAspectFill
            b.contentHorizontalAlignment = .fill
            b.contentVerticalAlignment = .fill
            b.addAction(UIAction { [weak self] _ in self?.onTap?(i) }, for: .touchUpInside)
            b.menu = UIMenu(children: [
                UIAction(title: "Xóa ảnh", image: UIImage(systemName: "trash"), attributes: .destructive) { [weak self] _ in
                    self?.onDelete?(rec)
                }
            ])
            contentView.addSubview(b)
            tiles.append(b)
            let side = PhotoGridCell.tileSide(width: max(bounds.width, 320))
            Task { [weak b] in
                let img = await ImageStore.thumbnail(dbPath: rec.data, maxPixel: side * UIScreen.main.scale)
                guard let b else { return }
                if let img { b.setImage(img, for: .normal) }
                else {
                    b.setImage(UIImage(systemName: "photo.badge.exclamationmark"), for: .normal)
                    b.imageView?.contentMode = .center
                    b.tintColor = .tertiaryLabel
                }
            }
        }
        var cfg = UIButton.Configuration.plain()
        cfg.image = uploading ? nil : UIImage(systemName: "plus")
        cfg.showsActivityIndicator = uploading
        cfg.title = nil
        let add = UIButton(configuration: cfg)
        add.backgroundColor = .secondarySystemFill
        add.layer.cornerRadius = 8
        add.isEnabled = !uploading
        add.addAction(UIAction { [weak self, weak add] _ in
            if let add { self?.onAdd?(add) }
        }, for: .touchUpInside)
        contentView.addSubview(add)
        tiles.append(add)
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let w = bounds.width
        let cols = PhotoGridCell.columns(width: w)
        let side = PhotoGridCell.tileSide(width: w)
        for (i, t) in tiles.enumerated() {
            let r = i / cols, c = i % cols
            t.frame = CGRect(x: PhotoGridCell.inset + CGFloat(c) * (side + PhotoGridCell.spacing),
                             y: PhotoGridCell.inset + CGFloat(r) * (side + PhotoGridCell.spacing),
                             width: side, height: side)
        }
    }
}

/// Serum zinc number entry for the selected period.
final class ZincCell: UITableViewCell, UITextFieldDelegate {
    let field = UITextField()
    private let saveButton = UIButton(type: .system)
    var onEdit: ((String) -> Void)?
    var onSave: ((String) -> Void)?

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none
        field.borderStyle = .roundedRect
        field.keyboardType = .decimalPad
        field.placeholder = "Nhập chỉ số"
        field.font = .systemFont(ofSize: 20)
        field.delegate = self
        field.addTarget(self, action: #selector(editing), for: .editingChanged)
        saveButton.configuration = .filled()
        saveButton.setTitle("Lưu", for: .normal)
        saveButton.addTarget(self, action: #selector(saveTapped), for: .touchUpInside)
        saveButton.setContentHuggingPriority(.required, for: .horizontal)
        let row = UIStackView(arrangedSubviews: [field, saveButton])
        row.spacing = 12
        row.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 12),
            row.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -12),
            row.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 16),
            row.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -16),
            field.heightAnchor.constraint(equalToConstant: 44),
        ])
        let bar = UIToolbar(frame: CGRect(x: 0, y: 0, width: 320, height: 44))
        bar.items = [UIBarButtonItem(systemItem: .flexibleSpace),
                     UIBarButtonItem(title: "Xong", style: .done, target: self, action: #selector(dismissKB))]
        field.inputAccessoryView = bar
    }
    required init?(coder: NSCoder) { fatalError() }

    func configure(text: String, saving: Bool) {
        if field.text != text { field.text = text }
        saveButton.isEnabled = !saving
        saveButton.setTitle(saving ? "Đang lưu…" : "Lưu", for: .normal)
    }

    @objc private func editing() { onEdit?(field.text ?? "") }
    @objc private func dismissKB() { field.resignFirstResponder() }
    @objc private func saveTapped() {
        field.resignFirstResponder()
        onSave?((field.text ?? "").trimmingCharacters(in: .whitespaces))
    }
}

/// A label with an inline-editable value. Tapping anywhere on the row starts editing.
/// Multi-line rows (address) let Return insert a line break; other rows end editing on Return.
final class InfoFieldCell: UITableViewCell, UITextViewDelegate {
    let field = UITextView()
    private let titleLabel = UILabel()
    private let placeholderLabel = UILabel()
    private var multiline = false
    /// Called when editing ends with the new text. Return false to revert the field.
    var onCommit: ((String) -> Bool)?
    private var committed = ""

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none

        titleLabel.font = .preferredFont(forTextStyle: .body)
        titleLabel.setContentHuggingPriority(.required, for: .horizontal)
        titleLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        field.font = .preferredFont(forTextStyle: .body)
        field.textColor = .secondaryLabel
        field.textAlignment = .right
        field.backgroundColor = .clear
        field.isScrollEnabled = false
        field.textContainerInset = .zero
        field.textContainer.lineFragmentPadding = 0
        field.autocorrectionType = .no
        field.returnKeyType = .done
        field.delegate = self
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let bar = UIToolbar(frame: CGRect(x: 0, y: 0, width: 320, height: 44))
        bar.items = [
            UIBarButtonItem(systemItem: .flexibleSpace),
            UIBarButtonItem(barButtonSystemItem: .done, target: field, action: #selector(UIResponder.resignFirstResponder)),
        ]
        field.inputAccessoryView = bar

        placeholderLabel.font = .preferredFont(forTextStyle: .body)
        placeholderLabel.textColor = .placeholderText
        placeholderLabel.textAlignment = .right
        placeholderLabel.numberOfLines = 0
        placeholderLabel.translatesAutoresizingMaskIntoConstraints = false
        field.addSubview(placeholderLabel)
        NSLayoutConstraint.activate([
            placeholderLabel.topAnchor.constraint(equalTo: field.topAnchor),
            placeholderLabel.leadingAnchor.constraint(equalTo: field.leadingAnchor),
            placeholderLabel.trailingAnchor.constraint(equalTo: field.trailingAnchor),
        ])

        let row = UIStackView(arrangedSubviews: [titleLabel, field])
        row.spacing = 12
        row.alignment = .top
        row.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: contentView.layoutMarginsGuide.topAnchor),
            row.bottomAnchor.constraint(equalTo: contentView.layoutMarginsGuide.bottomAnchor),
            row.leadingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.trailingAnchor),
        ])
        contentView.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(focusField)))
    }
    required init?(coder: NSCoder) { fatalError() }

    func configure(title: String, value: String, placeholder: String, keyboard: UIKeyboardType, multiline: Bool) {
        titleLabel.text = title
        field.keyboardType = keyboard
        self.multiline = multiline
        committed = value
        field.text = value
        placeholderLabel.text = placeholder
        placeholderLabel.isHidden = !value.isEmpty
    }

    @objc private func focusField() { field.becomeFirstResponder() }

    func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
        if text == "\n" && !multiline {
            textView.resignFirstResponder()
            return false
        }
        return true
    }

    func textViewDidChange(_ textView: UITextView) {
        placeholderLabel.isHidden = !textView.text.isEmpty
    }

    func textViewDidEndEditing(_ textView: UITextView) {
        let text = textView.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text != committed {
            if onCommit?(text) == true {
                committed = text
                textView.text = text
            } else {
                textView.text = committed
            }
        }
        placeholderLabel.isHidden = !textView.text.isEmpty
    }
}
