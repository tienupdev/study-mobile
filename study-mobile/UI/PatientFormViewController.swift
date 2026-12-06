import UIKit

/// Create or edit a patient.
final class PatientFormViewController: UIViewController {
    private let existing: Patient?
    /// Called with the patient id after a successful save.
    var onSaved: ((Int) -> Void)?

    private let codeField = UITextField()
    private let nameField = UITextField()
    private let datePicker = UIDatePicker()
    private let genderControl = UISegmentedControl(items: Gender.allCases.map { $0.label })
    private let addressField = UITextField()
    private let phoneField = UITextField()
    private let scroll = UIScrollView()

    init(patient: Patient?) {
        existing = patient
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemGroupedBackground
        title = existing == nil ? "Thêm bệnh nhân" : "Sửa thông tin"
        navigationItem.leftBarButtonItem = UIBarButtonItem(title: "Hủy", style: .plain, target: self, action: #selector(cancel))
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: "Lưu", style: .done, target: self, action: #selector(save))

        func style(_ f: UITextField, _ placeholder: String) {
            f.placeholder = placeholder
            f.borderStyle = .roundedRect
            f.autocorrectionType = .no
            f.heightAnchor.constraint(equalToConstant: 44).isActive = true
        }
        style(codeField, "Mã số bệnh nhân"); codeField.autocapitalizationType = .allCharacters
        style(nameField, "Họ tên bệnh nhân"); nameField.autocapitalizationType = .words; nameField.autocorrectionType = .no
        style(addressField, "Địa chỉ")
        style(phoneField, "Số điện thoại"); phoneField.keyboardType = .phonePad

        datePicker.datePickerMode = .date
        datePicker.preferredDatePickerStyle = .compact
        datePicker.timeZone = TimeZone(identifier: "UTC")
        datePicker.maximumDate = Date()
        datePicker.date = Fmt.parseISODate("1990-01-01") ?? Date()
        genderControl.selectedSegmentIndex = 0

        if let p = existing {
            codeField.text = p.code
            nameField.text = p.fullName
            datePicker.date = Fmt.parseISODate(p.dateOfBirth) ?? datePicker.date
            genderControl.selectedSegmentIndex = Gender.allCases.firstIndex(of: p.gender) ?? 0
            addressField.text = p.address
            phoneField.text = p.phone
        }

        func labeled(_ text: String, _ v: UIView, required: Bool = false) -> UIStackView {
            let l = UILabel()
            l.font = .preferredFont(forTextStyle: .footnote)
            l.textColor = .secondaryLabel
            l.text = required ? "\(text) *" : text
            let s = UIStackView(arrangedSubviews: [l, v])
            s.axis = .vertical
            s.spacing = 6
            return s
        }
        let dateRow = UIStackView(arrangedSubviews: [datePicker, UIView()])
        let stack = UIStackView(arrangedSubviews: [
            labeled("Mã số bệnh nhân", codeField, required: true),
            labeled("Họ tên bệnh nhân", nameField, required: true),
            labeled("Ngày tháng năm sinh", dateRow, required: true),
            labeled("Giới tính", genderControl, required: true),
            labeled("Địa chỉ", addressField),
            labeled("Số điện thoại", phoneField),
        ])
        stack.axis = .vertical
        stack.spacing = 18
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.keyboardDismissMode = .interactive
        view.addSubview(scroll)
        scroll.addSubview(stack)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: view.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 20),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -20),
            stack.leadingAnchor.constraint(equalTo: scroll.frameLayoutGuide.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: scroll.frameLayoutGuide.trailingAnchor, constant: -20),
        ])
    }

    @objc private func cancel() { dismiss(animated: true) }

    @objc private func save() {
        let code = (codeField.text ?? "").trimmingCharacters(in: .whitespaces)
        let name = (nameField.text ?? "").trimmingCharacters(in: .whitespaces)
        guard !code.isEmpty else { return showError(StudyDB.DBError(message: "Vui lòng nhập mã số bệnh nhân"), title: "Thiếu thông tin") }
        guard !name.isEmpty else { return showError(StudyDB.DBError(message: "Vui lòng nhập họ tên"), title: "Thiếu thông tin") }
        let gender = Gender.allCases[max(0, genderControl.selectedSegmentIndex)]
        let dob = Fmt.isoDate(datePicker.date)
        let address = addressField.text ?? ""
        let phone = phoneField.text ?? ""
        navigationItem.rightBarButtonItem?.isEnabled = false
        Task {
            do {
                let id: Int
                if var p = existing {
                    p.code = code; p.fullName = name; p.dateOfBirth = dob
                    p.gender = gender; p.address = address; p.phone = phone
                    try await StudyDB.shared.updatePatient(p)
                    id = p.id
                } else {
                    id = try await StudyDB.shared.createPatient(code: code, fullName: name, dateOfBirth: dob,
                                                                gender: gender, address: address, phone: phone)
                }
                dismiss(animated: true) { self.onSaved?(id) }
            } catch {
                navigationItem.rightBarButtonItem?.isEnabled = true
                showError(error, title: "Không lưu được")
            }
        }
    }
}
