import UIKit
import PhotosUI

final class PatientDetailViewController: UITableViewController, PHPickerViewControllerDelegate,
                                         UIImagePickerControllerDelegate, UINavigationControllerDelegate {
    private enum Section: Int, CaseIterable { case info, tabs, patient, prescription, zinc }

    private let patientId: Int
    private var patient: Patient?
    private var records: [PatientRecord] = []
    private var period: TimePoint = .before_treatment
    private var zincDraft = ""
    private var zincSaving = false
    private var uploading: Set<PhotoCategory> = []
    private var pendingCategory: PhotoCategory = .patient

    init(patientId: Int) {
        self.patientId = patientId
        super.init(style: .grouped)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Bệnh nhân"
        navigationItem.largeTitleDisplayMode = .never
        navigationItem.rightBarButtonItems = [
            UIBarButtonItem(image: UIImage(systemName: "trash"), style: .plain, target: self, action: #selector(deleteTapped)),
            UIBarButtonItem(title: "Sửa", style: .plain, target: self, action: #selector(editTapped)),
        ]
        navigationItem.rightBarButtonItems?.first?.tintColor = .systemRed
        tableView.keyboardDismissMode = .interactive
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "info")
        tableView.register(PeriodTabsCell.self, forCellReuseIdentifier: "tabs")
        tableView.register(PhotoGridCell.self, forCellReuseIdentifier: "grid")
        tableView.register(ZincCell.self, forCellReuseIdentifier: "zinc")
        refreshControl = UIRefreshControl()
        refreshControl?.addTarget(self, action: #selector(reload), for: .valueChanged)
        reload()
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate(alongsideTransition: nil) { _ in self.tableView.reloadData() }
    }

    // MARK: Data

    @objc private func reload() {
        Task {
            do {
                async let p = StudyDB.shared.getPatient(id: patientId)
                async let r = StudyDB.shared.listRecords(patientId: patientId)
                patient = try await p
                records = try await r
                title = patient?.fullName
                zincDraft = zincValue(for: period)
                tableView.reloadData()
            } catch {
                showError(error, title: "Không tải được dữ liệu")
            }
            refreshControl?.endRefreshing()
        }
    }

    private func recs(_ cat: PhotoCategory) -> [PatientRecord] {
        records.filter { $0.category == cat && $0.timePoint == period }
    }

    private func zincValue(for tp: TimePoint) -> String {
        records.last(where: { $0.category == .serum_zinc && $0.timePoint == tp })?.data ?? ""
    }

    @objc private func editTapped() {
        guard let p = patient else { return }
        let form = PatientFormViewController(patient: p)
        form.onSaved = { [weak self] _ in self?.reload() }
        present(UINavigationController(rootViewController: form), animated: true)
    }

    @objc private func deleteTapped() {
        guard let p = patient else { return }
        confirm(title: "Xóa bệnh nhân?", message: "Hành động này sẽ xóa \(p.fullName) và toàn bộ ảnh liên quan. Không thể hoàn tác.", destructiveTitle: "Xóa") {
            Task {
                do {
                    let paths = try await StudyDB.shared.deletePatient(id: p.id)
                    paths.forEach { ImageStore.delete(dbPath: $0) }
                    self.navigationController?.popViewController(animated: true)
                } catch { self.showError(error) }
            }
        }
    }

    // MARK: Table

    override func numberOfSections(in tableView: UITableView) -> Int { patient == nil ? 0 : Section.allCases.count }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        Section(rawValue: section) == .info ? 6 : 1
    }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        switch Section(rawValue: section)! {
        case .info: return "Thông tin"
        case .tabs: return "Theo giai đoạn"
        case .patient: return PhotoCategory.patient.label
        case .prescription: return PhotoCategory.prescription.label
        case .zinc: return PhotoCategory.serum_zinc.label
        }
    }

    override func tableView(_ tableView: UITableView, heightForRowAt indexPath: IndexPath) -> CGFloat {
        switch Section(rawValue: indexPath.section)! {
        case .patient: return PhotoGridCell.height(count: recs(.patient).count, width: tableView.bounds.width)
        case .prescription: return PhotoGridCell.height(count: recs(.prescription).count, width: tableView.bounds.width)
        default: return UITableView.automaticDimension
        }
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        guard let p = patient else { return UITableViewCell() }
        switch Section(rawValue: indexPath.section)! {
        case .info:
            let cell = UITableViewCell(style: .value1, reuseIdentifier: nil)
            cell.selectionStyle = .none
            let rows: [(String, String)] = [
                ("Mã số", p.code), ("Họ tên", p.fullName), ("Ngày sinh", Fmt.date(p.dateOfBirth)),
                ("Giới tính", p.gender.label), ("Địa chỉ", p.address.isEmpty ? "—" : p.address),
                ("Điện thoại", p.phone.isEmpty ? "—" : p.phone),
            ]
            cell.textLabel?.text = rows[indexPath.row].0
            cell.detailTextLabel?.text = rows[indexPath.row].1
            cell.detailTextLabel?.numberOfLines = 0
            return cell
        case .tabs:
            let cell = tableView.dequeueReusableCell(withIdentifier: "tabs", for: indexPath) as! PeriodTabsCell
            cell.control.selectedSegmentIndex = TimePoint.allCases.firstIndex(of: period) ?? 0
            cell.onChange = { [weak self] tp in
                guard let self else { return }
                self.view.endEditing(true)
                self.period = tp
                self.zincDraft = self.zincValue(for: tp)
                self.tableView.reloadSections(IndexSet(integersIn: Section.patient.rawValue...Section.zinc.rawValue), with: .none)
            }
            return cell
        case .patient, .prescription:
            let cat: PhotoCategory = Section(rawValue: indexPath.section) == .patient ? .patient : .prescription
            let cell = tableView.dequeueReusableCell(withIdentifier: "grid", for: indexPath) as! PhotoGridCell
            let list = recs(cat)
            cell.configure(records: list, uploading: uploading.contains(cat))
            cell.onTap = { [weak self] i in
                let v = PhotoViewerViewController(paths: list.map { $0.data }, index: i)
                self?.present(v, animated: true)
            }
            cell.onDelete = { [weak self] rec in self?.deletePhoto(rec) }
            cell.onAdd = { [weak self] source in self?.chooseSource(for: cat, from: source) }
            return cell
        case .zinc:
            let cell = tableView.dequeueReusableCell(withIdentifier: "zinc", for: indexPath) as! ZincCell
            cell.configure(text: zincDraft, saving: zincSaving)
            cell.onEdit = { [weak self] t in self?.zincDraft = t }
            cell.onSave = { [weak self] t in self?.saveZinc(t) }
            return cell
        }
    }

    // MARK: Zinc

    private func saveZinc(_ value: String) {
        guard !value.isEmpty else { return }
        let tp = period
        zincSaving = true
        tableView.reloadSections([Section.zinc.rawValue], with: .none)
        Task {
            do {
                try await StudyDB.shared.addRecord(patientId: patientId, category: .serum_zinc, timePoint: tp, data: value)
                records = try await StudyDB.shared.listRecords(patientId: patientId)
            } catch { showError(error, title: "Không lưu được") }
            zincSaving = false
            zincDraft = zincValue(for: period)
            tableView.reloadSections([Section.zinc.rawValue], with: .none)
        }
    }

    // MARK: Photos

    private func deletePhoto(_ rec: PatientRecord) {
        confirm(title: "Xóa ảnh?", message: "Ảnh sẽ bị xóa vĩnh viễn.", destructiveTitle: "Xóa") {
            Task {
                do {
                    try await StudyDB.shared.deleteRecord(patientId: self.patientId, recordId: rec.id)
                    ImageStore.delete(dbPath: rec.data)
                    self.records.removeAll { $0.id == rec.id }
                    self.tableView.reloadData()
                } catch { self.showError(error, title: "Xóa ảnh thất bại") }
            }
        }
    }

    private func chooseSource(for cat: PhotoCategory, from source: UIView) {
        pendingCategory = cat
        let sheet = UIAlertController(title: "Thêm ảnh", message: PhotoCategory.patient == cat || cat == .prescription ? "\(cat.label) • \(period.label)" : nil, preferredStyle: .actionSheet)
        if UIImagePickerController.isSourceTypeAvailable(.camera) {
            sheet.addAction(UIAlertAction(title: "Chụp ảnh", style: .default) { _ in
                let pk = UIImagePickerController()
                pk.sourceType = .camera
                pk.delegate = self
                self.present(pk, animated: true)
            })
        }
        sheet.addAction(UIAlertAction(title: "Chọn từ thư viện", style: .default) { _ in
            var cfg = PHPickerConfiguration()
            cfg.filter = .images
            cfg.selectionLimit = 0
            let pk = PHPickerViewController(configuration: cfg)
            pk.delegate = self
            self.present(pk, animated: true)
        })
        sheet.addAction(UIAlertAction(title: "Hủy", style: .cancel))
        sheet.popoverPresentationController?.sourceView = source
        sheet.popoverPresentationController?.sourceRect = source.bounds
        present(sheet, animated: true)
    }

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true)
        guard !results.isEmpty else { return }
        let cat = pendingCategory, tp = period
        Task {
            var images: [UIImage] = []
            for r in results {
                if let img = await Self.loadImage(r.itemProvider) { images.append(img) }
            }
            await upload(images, category: cat, timePoint: tp)
        }
    }

    func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
        picker.dismiss(animated: true)
        guard let img = info[.originalImage] as? UIImage else { return }
        let cat = pendingCategory, tp = period
        Task { await upload([img], category: cat, timePoint: tp) }
    }

    func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { picker.dismiss(animated: true) }

    private static func loadImage(_ p: NSItemProvider) async -> UIImage? {
        await withCheckedContinuation { cont in
            guard p.canLoadObject(ofClass: UIImage.self) else { return cont.resume(returning: nil) }
            p.loadObject(ofClass: UIImage.self) { obj, _ in cont.resume(returning: obj as? UIImage) }
        }
    }

    private func upload(_ images: [UIImage], category: PhotoCategory, timePoint: TimePoint) async {
        guard !images.isEmpty else { return }
        uploading.insert(category)
        tableView.reloadData()
        var failure: Error?
        for img in images {
            var savedPath: String?
            do {
                let path = try ImageStore.save(img, category: category)
                savedPath = path
                try await StudyDB.shared.addRecord(patientId: patientId, category: category, timePoint: timePoint, data: path)
            } catch {
                if let savedPath { ImageStore.delete(dbPath: savedPath) }
                failure = error
            }
        }
        uploading.remove(category)
        do { records = try await StudyDB.shared.listRecords(patientId: patientId) } catch { failure = failure ?? error }
        tableView.reloadData()
        if let failure { showError(failure, title: "Tải ảnh thất bại") }
    }
}
