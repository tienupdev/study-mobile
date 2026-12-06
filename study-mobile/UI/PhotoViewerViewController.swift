import UIKit

/// Full-screen swipeable, zoomable image preview.
final class PhotoViewerViewController: UIViewController, UICollectionViewDataSource, UICollectionViewDelegateFlowLayout {
    private let paths: [String]
    private var index: Int
    private var collection: UICollectionView!
    private let counter = UILabel()
    private var didScrollToStart = false

    init(paths: [String], index: Int) {
        self.paths = paths
        self.index = index
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .fullScreen
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        let layout = UICollectionViewFlowLayout()
        layout.scrollDirection = .horizontal
        layout.minimumLineSpacing = 0
        layout.minimumInteritemSpacing = 0
        collection = UICollectionView(frame: .zero, collectionViewLayout: layout)
        collection.isPagingEnabled = true
        collection.backgroundColor = .black
        collection.dataSource = self
        collection.delegate = self
        collection.showsHorizontalScrollIndicator = false
        collection.register(ZoomCell.self, forCellWithReuseIdentifier: "z")
        collection.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(collection)

        var cfg = UIButton.Configuration.filled()
        cfg.image = UIImage(systemName: "xmark")
        cfg.baseBackgroundColor = UIColor.white.withAlphaComponent(0.2)
        cfg.baseForegroundColor = .white
        cfg.cornerStyle = .capsule
        let close = UIButton(configuration: cfg)
        close.addTarget(self, action: #selector(closeTapped), for: .touchUpInside)
        close.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(close)

        counter.textColor = .white
        counter.font = .preferredFont(forTextStyle: .subheadline)
        counter.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(counter)

        NSLayoutConstraint.activate([
            collection.topAnchor.constraint(equalTo: view.topAnchor),
            collection.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            collection.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            collection.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            close.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            close.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            counter.centerYAnchor.constraint(equalTo: close.centerYAnchor),
            counter.centerXAnchor.constraint(equalTo: view.centerXAnchor),
        ])
        updateCounter()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if !didScrollToStart && collection.bounds.width > 0 {
            didScrollToStart = true
            collection.scrollToItem(at: IndexPath(item: index, section: 0), at: .centeredHorizontally, animated: false)
        }
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate(alongsideTransition: { _ in
            self.collection.collectionViewLayout.invalidateLayout()
            self.collection.scrollToItem(at: IndexPath(item: self.index, section: 0), at: .centeredHorizontally, animated: false)
        })
    }

    private func updateCounter() { counter.text = "\(index + 1) / \(paths.count)" }
    @objc private func closeTapped() { dismiss(animated: true) }

    func collectionView(_ cv: UICollectionView, numberOfItemsInSection section: Int) -> Int { paths.count }
    func collectionView(_ cv: UICollectionView, cellForItemAt ip: IndexPath) -> UICollectionViewCell {
        let c = cv.dequeueReusableCell(withReuseIdentifier: "z", for: ip) as! ZoomCell
        c.load(path: paths[ip.item])
        return c
    }
    func collectionView(_ cv: UICollectionView, layout: UICollectionViewLayout, sizeForItemAt ip: IndexPath) -> CGSize {
        cv.bounds.size
    }
    func scrollViewDidEndDecelerating(_ sv: UIScrollView) {
        guard sv === collection, sv.bounds.width > 0 else { return }
        index = Int(round(sv.contentOffset.x / sv.bounds.width))
        updateCounter()
    }
}

private final class ZoomCell: UICollectionViewCell, UIScrollViewDelegate {
    private let scroll = UIScrollView()
    private let imageView = UIImageView()
    private let spinner = UIActivityIndicatorView(style: .large)
    private var currentPath: String?

    override init(frame: CGRect) {
        super.init(frame: frame)
        scroll.delegate = self
        scroll.minimumZoomScale = 1
        scroll.maximumZoomScale = 5
        scroll.showsVerticalScrollIndicator = false
        scroll.showsHorizontalScrollIndicator = false
        scroll.frame = contentView.bounds
        scroll.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        imageView.contentMode = .scaleAspectFit
        imageView.frame = scroll.bounds
        imageView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        scroll.addSubview(imageView)
        contentView.addSubview(scroll)
        spinner.color = .white
        spinner.center = CGPoint(x: contentView.bounds.midX, y: contentView.bounds.midY)
        spinner.autoresizingMask = [.flexibleTopMargin, .flexibleBottomMargin, .flexibleLeftMargin, .flexibleRightMargin]
        contentView.addSubview(spinner)
        let dbl = UITapGestureRecognizer(target: self, action: #selector(doubleTap(_:)))
        dbl.numberOfTapsRequired = 2
        scroll.addGestureRecognizer(dbl)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func prepareForReuse() {
        super.prepareForReuse()
        scroll.zoomScale = 1
        imageView.image = nil
        currentPath = nil
    }

    func load(path: String) {
        currentPath = path
        spinner.startAnimating()
        Task { [self] in
            let img = await ImageStore.fullImage(dbPath: path)
            guard currentPath == path else { return }
            spinner.stopAnimating()
            imageView.image = img ?? UIImage(systemName: "photo.badge.exclamationmark")?.withTintColor(.gray, renderingMode: .alwaysOriginal)
        }
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

    @objc private func doubleTap(_ g: UITapGestureRecognizer) {
        if scroll.zoomScale > 1 {
            scroll.setZoomScale(1, animated: true)
        } else {
            let p = g.location(in: imageView)
            let w = scroll.bounds.width / 2.5, h = scroll.bounds.height / 2.5
            scroll.zoom(to: CGRect(x: p.x - w / 2, y: p.y - h / 2, width: w, height: h), animated: true)
        }
    }
}
