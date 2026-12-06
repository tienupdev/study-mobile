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

        navigationItem.rightBarButtonItem = UIBarButtonItem(barButtonSystemItem: .add, target: self, action: #selector(addTapped))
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
