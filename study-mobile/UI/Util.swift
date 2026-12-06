import UIKit

enum Fmt {
    /// "1990-05-12" -> "12/05/1990"
    static func date(_ iso: String) -> String {
        let p = iso.prefix(10).split(separator: "-")
        guard p.count == 3 else { return iso.isEmpty ? "—" : iso }
        return "\(p[2])/\(p[1])/\(p[0])"
    }
    static func isoDate(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: d)
    }
    static func parseISODate(_ s: String) -> Date? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd"
        return f.date(from: String(s.prefix(10)))
    }
}

extension String {
    /// Lower-cased and diacritic-free (incl. đ) for Vietnamese-friendly search.
    var folded: String {
        folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "vi"))
            .replacingOccurrences(of: "đ", with: "d")
    }
}

enum Palette {
    /// Status dot colour for a record count (0...3), same as the web app.
    static func dot(_ count: Int) -> UIColor {
        switch count {
        case 0: return UIColor(red: 0xf5/255, green: 0xf5/255, blue: 0xf5/255, alpha: 1)
        case 1: return UIColor(red: 0xef/255, green: 0x44/255, blue: 0x44/255, alpha: 1)
        case 2: return UIColor(red: 0xf9/255, green: 0xd6/255, blue: 0x02/255, alpha: 1)
        default: return UIColor(red: 0x10/255, green: 0xb9/255, blue: 0x81/255, alpha: 1)
        }
    }
}

extension UIViewController {
    func showError(_ error: Error, title: String = "Lỗi") {
        let a = UIAlertController(title: title, message: (error as? LocalizedError)?.errorDescription ?? "\(error)", preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "Đóng", style: .default))
        present(a, animated: true)
    }

    func confirm(title: String, message: String, destructiveTitle: String, handler: @escaping () -> Void) {
        let a = UIAlertController(title: title, message: message, preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "Hủy", style: .cancel))
        a.addAction(UIAlertAction(title: destructiveTitle, style: .destructive) { _ in handler() })
        present(a, animated: true)
    }
}

/// Row of four status dots (before treatment, week 4, 8, 12).
final class DotsView: UIStackView {
    private var dots: [UIView] = []
    override init(frame: CGRect) {
        super.init(frame: frame)
        axis = .horizontal
        spacing = 8
        alignment = .center
        for _ in 0..<4 {
            let d = UIView()
            d.layer.cornerRadius = 10
            d.layer.borderWidth = 1
            d.layer.borderColor = UIColor.separator.cgColor
            d.translatesAutoresizingMaskIntoConstraints = false
            d.widthAnchor.constraint(equalToConstant: 20).isActive = true
            d.heightAnchor.constraint(equalToConstant: 20).isActive = true
            addArrangedSubview(d)
            dots.append(d)
        }
    }
    required init(coder: NSCoder) { fatalError() }

    func set(_ counts: [Int]) {
        for (i, d) in dots.enumerated() {
            d.backgroundColor = Palette.dot(i < counts.count ? counts[i] : 0)
        }
    }
}
