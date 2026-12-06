import UIKit

final class PatientCell: UITableViewCell {
    static let reuseID = "PatientCell"
    private let idLabel = UILabel()
    private let nameLabel = UILabel()
    private let dots = DotsView()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        accessoryType = .disclosureIndicator
        idLabel.font = .monospacedDigitSystemFont(ofSize: 15, weight: .regular)
        idLabel.textColor = .secondaryLabel
        idLabel.setContentHuggingPriority(.required, for: .horizontal)
        idLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        idLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 35).isActive = true
        nameLabel.font = .preferredFont(forTextStyle: .headline)
        nameLabel.numberOfLines = 2
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        dots.setContentHuggingPriority(.required, for: .horizontal)
        dots.setContentCompressionResistancePriority(.required, for: .horizontal)
        let row = UIStackView(arrangedSubviews: [idLabel, nameLabel, dots])
        row.axis = .horizontal
        row.spacing = 12
        row.alignment = .center
        row.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 12),
            row.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -12),
            row.leadingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.trailingAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func configure(_ p: Patient) {
        idLabel.text = "\(p.id)"
        nameLabel.text = p.fullName
        dots.set(p.recordCounts)
    }
}

final class PatientListViewController: UITableViewController, UISearchResultsUpdating {
    private var all: [Patient] = []
    private var shown: [Patient] = []
    private let search = UISearchController(searchResultsController: nil)
    private var hasLoaded = false
    private var syncButton: UIBarButtonItem!
    private var offeredInitialPull = false

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Bệnh nhân"
        navigationController?.navigationBar.prefersLargeTitles = true

        search.searchResultsUpdater = self
        search.obscuresBackgroundDuringPresentation = false
        search.searchBar.placeholder = "Tìm theo tên"
        navigationItem.searchController = search
        navigationItem.hidesSearchBarWhenScrolling = false
        definesPresentationContext = true

        let addButton = UIBarButtonItem(barButtonSystemItem: .add, target: self, action: #selector(addTapped))
        syncButton = UIBarButtonItem(image: UIImage(systemName: "icloud.and.arrow.up"), style: .plain,
                                     target: self, action: #selector(syncTapped))
        syncButton.accessibilityLabel = "Đồng bộ với máy chủ"
        navigationItem.rightBarButtonItems = [addButton, syncButton]
        tableView.register(PatientCell.self, forCellReuseIdentifier: PatientCell.reuseID)
        NotificationCenter.default.addObserver(self, selector: #selector(reload), name: .patientDidChange, object: nil)
        tableView.keyboardDismissMode = .onDrag
        refreshControl = UIRefreshControl()
        refreshControl?.addTarget(self, action: #selector(reload), for: .valueChanged)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        reload()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if !offeredInitialPull {
            offeredInitialPull = true
            Task { await offerInitialPull() }
        }
    }

    @objc private func reload() {
        Task { [self] in
            do {
                all = try await StudyDB.shared.listPatients()
                hasLoaded = true
                applyFilter()
            } catch {
                showError(error, title: "Không tải được danh sách")
            }
            refreshControl?.endRefreshing()
            await updateSyncButton()
        }
    }

    // MARK: Sync with remote

    /// Filled cloud icon = there are local changes not yet on the server.
    private func updateSyncButton() async {
        let pending = (try? await StudyDB.shared.pendingCount()) ?? 0
        syncButton.image = UIImage(systemName: pending > 0 ? "icloud.and.arrow.up.fill" : "icloud.and.arrow.up")
        syncButton.accessibilityValue = pending > 0 ? "\(pending) thay đổi chưa gửi" : "Đã đồng bộ"
    }

    @objc private func syncTapped() {
        Task { [self] in
            let pending = (try? await StudyDB.shared.pendingCount()) ?? 0
            guard pending > 0 else {
                showInfo(title: "Đã đồng bộ", message: "Không có thay đổi nào cần gửi lên máy chủ.")
                return
            }
            let busy = await presentBusy("Đang gửi \(pending) thay đổi…")
            do {
                let report = try await RemoteSync.push()
                await dismissBusy(busy)
                showInfo(title: "Đồng bộ xong", message: "Đã gửi: \(report.summary).")
            } catch {
                await dismissBusy(busy)
                showError(error, title: "Đồng bộ thất bại")
            }
            reload()
        }
    }

    /// First launch with an empty local database: offer to download the existing remote data once.
    private func offerInitialPull() async {
        guard (try? await StudyDB.shared.initialPullState()) == nil else { return }
        if ((try? await StudyDB.shared.localPatientCount()) ?? 0) > 0 {
            try? await StudyDB.shared.setInitialPullState("skipped")
            return
        }
        let a = UIAlertController(
            title: "Tải dữ liệu từ máy chủ?",
            message: "Ứng dụng giờ lưu dữ liệu trên máy. Tải dữ liệu hiện có từ máy chủ về một lần? (Chỉ tải dữ liệu, không tải ảnh.)",
            preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "Bắt đầu trống", style: .cancel) { _ in
            Task { try? await StudyDB.shared.setInitialPullState("skipped") }
        })
        a.addAction(UIAlertAction(title: "Tải về", style: .default) { [weak self] _ in
            Task { await self?.runInitialPull() }
        })
        present(a, animated: true)
    }

    private func runInitialPull() async {
        let busy = await presentBusy("Đang tải dữ liệu…")
        do {
            let report = try await RemoteSync.pullInitial()
            await dismissBusy(busy)
            showInfo(title: "Đã tải xong", message: "Đã tải: \(report.summary).")
        } catch {
            // Not marked as done: the question comes back on the next launch.
            await dismissBusy(busy)
            showError(error, title: "Không tải được dữ liệu")
        }
        reload()
    }

    private func presentBusy(_ text: String) async -> UIAlertController {
        let a = UIAlertController(title: text, message: "\n", preferredStyle: .alert)
        let spinner = UIActivityIndicatorView(style: .medium)
        spinner.translatesAutoresizingMaskIntoConstraints = false
        spinner.startAnimating()
        a.view.addSubview(spinner)
        NSLayoutConstraint.activate([
            spinner.centerXAnchor.constraint(equalTo: a.view.centerXAnchor),
            spinner.bottomAnchor.constraint(equalTo: a.view.bottomAnchor, constant: -20),
        ])
        // Wait until it is on screen, otherwise a fast sync could dismiss it before it appears.
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            present(a, animated: true) { cont.resume() }
        }
        return a
    }

    private func dismissBusy(_ a: UIAlertController) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            a.dismiss(animated: true) { cont.resume() }
        }
    }

    private func applyFilter() {
        let q = (search.searchBar.text ?? "").trimmingCharacters(in: .whitespaces).folded
        shown = q.isEmpty ? all : all.filter { $0.fullName.folded.contains(q) }
        title = "Bệnh nhân (\(all.count))"
        tableView.reloadData()
    }

    func updateSearchResults(for searchController: UISearchController) { applyFilter() }

    @objc private func addTapped() {
        let form = PatientFormViewController()
        form.onSaved = { [weak self] newId in
            guard let self else { return }
            self.navigationController?.pushViewController(PatientDetailViewController(patientId: newId), animated: true)
        }
        present(UINavigationController(rootViewController: form), animated: true)
    }

    // MARK: Table

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { shown.count }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: PatientCell.reuseID, for: indexPath) as! PatientCell
        cell.configure(shown[indexPath.row])
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        navigationController?.pushViewController(PatientDetailViewController(patientId: shown[indexPath.row].id), animated: true)
    }

    override func tableView(_ tableView: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        let p = shown[indexPath.row]
        let del = UIContextualAction(style: .destructive, title: "Xóa") { [weak self] _, _, done in
            guard let self else { return done(false) }
            self.confirm(title: "Xóa bệnh nhân?", message: "Hành động này sẽ xóa \(p.fullName) và toàn bộ ảnh liên quan. Không thể hoàn tác.", destructiveTitle: "Xóa") {
                Task { [self] in
                    do {
                        let paths = try await StudyDB.shared.deletePatient(id: p.id)
                        paths.forEach { ImageStore.delete(dbPath: $0) }
                        self.reload()
                        done(true)
                    } catch { self.showError(error); done(false) }
                }
            }
        }
        return UISwipeActionsConfiguration(actions: [del])
    }
}
