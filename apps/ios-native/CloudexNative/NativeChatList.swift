import SwiftUI
import UIKit

@MainActor
final class ChatListActions: ObservableObject {
    var scroll: ((String?) -> Void)?
    var preserve: (() -> Void)?
    func showLatest() { scroll?(nil) }
    func showMessage(_ id: String) { scroll?(id) }
    func preserveReadingPosition() { preserve?() }
}

// UIKit owns measurement, reuse and scrolling. SwiftUI owns only each row's content.
struct NativeChatList<Row: Identifiable & Equatable, RowView: View>: UIViewRepresentable where Row.ID == String {
    let conversationID: String
    let rows: [Row]
    let ready: Bool
    let hasMore: Bool
    let loadingOlder: Bool
    let presentationKey: String
    let actions: ChatListActions
    let onLatestVisibilityChanged: (Bool) -> Void
    let onLoadOlder: () -> Void
    @ViewBuilder let rowContent: (Row) -> RowView

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> ChatCollectionView {
        let layout = UICollectionViewCompositionalLayout { _, environment in
            let largeText = environment.traitCollection.preferredContentSizeCategory.isAccessibilityCategory
            let item = NSCollectionLayoutItem(layoutSize: .init(widthDimension: .fractionalWidth(1), heightDimension: .estimated(120)))
            let group = NSCollectionLayoutGroup.vertical(layoutSize: item.layoutSize, subitems: [item])
            let section = NSCollectionLayoutSection(group: group)
            section.interGroupSpacing = largeText ? 12 : 16
            section.contentInsets = .init(top: largeText ? 12 : 16, leading: CloudexTheme.edge,
                                          bottom: largeText ? 6 : 12, trailing: CloudexTheme.edge)
            return section
        }
        let view = ChatCollectionView(frame: .zero, collectionViewLayout: layout)
        view.backgroundColor = CloudexTheme.canvasUI
        view.alwaysBounceVertical = true
        view.keyboardDismissMode = .interactive
        view.accessibilityIdentifier = "chat-history"
        view.delegate = context.coordinator
        view.register(UICollectionViewCell.self, forCellWithReuseIdentifier: "message")
        view.selfSizingInvalidation = .enabledIncludingConstraints
        context.coordinator.attach(view)
        return view
    }

    func updateUIView(_ view: ChatCollectionView, context: Context) { context.coordinator.update(self) }

    static func dismantleUIView(_ view: ChatCollectionView, coordinator: Coordinator) {
        view.delegate = nil
        view.afterLayout = nil
        coordinator.parent.actions.scroll = nil
        coordinator.parent.actions.preserve = nil
    }

    @MainActor
    final class Coordinator: NSObject, UICollectionViewDelegate {
        var parent: NativeChatList
        weak var view: ChatCollectionView?
        var dataSource: UICollectionViewDiffableDataSource<Int, String>!
        var indexByID: [String: Int] = [:]
        var ordered: [Row] = []
        var conversationID = ""
        var presentationKey = ""
        var following = true
        private var latestVisible = true
        var positioned = false
        var applying = false
        var pendingUpdate: NativeChatList?
        var adjusting = false
        var requestedOlder = false
        private enum ScrollTarget {
            case latest
            case message(String)
        }
        private var pendingTarget: ScrollTarget?
        var anchor: (id: String, distance: CGFloat)?

        init(_ parent: NativeChatList) { self.parent = parent }

        func attach(_ view: ChatCollectionView) {
            self.view = view
            dataSource = UICollectionViewDiffableDataSource<Int, String>(collectionView: view) { [weak self] collection, path, id in
                guard let self, let index = self.indexByID[id] else { return nil }
                let cell = collection.dequeueReusableCell(withReuseIdentifier: "message", for: path)
                self.configure(cell, row: self.ordered[index])
                cell.backgroundColor = .clear
                return cell
            }
            view.afterLayout = { [weak self] in self?.settlePosition() }
            parent.actions.scroll = { [weak self] id in self?.scroll(to: id) }
            parent.actions.preserve = { [weak self] in self?.preservePosition() }
        }

        private func configure(_ cell: UICollectionViewCell, row: Row) {
            cell.contentConfiguration = UIHostingConfiguration {
                parent.rowContent(row).id(row.id).id(conversationID)
            }.margins(.all, 0)
        }

        func update(_ next: NativeChatList) {
            guard let view else { return }
            // Keep the row provider and its conversation together until the gesture ends.
            guard !applying, !view.isDragging, !view.isDecelerating else { pendingUpdate = next; return }
            pendingUpdate = nil
            parent = next
            let switched = conversationID != next.conversationID
            if switched {
                conversationID = next.conversationID
                positioned = false
                following = true
                reportLatestVisibility()
                anchor = nil
                pendingTarget = nil
                requestedOlder = false
            }
            if !next.loadingOlder { requestedOlder = false }
            let presentationChanged = switched || presentationKey != next.presentationKey
            presentationKey = next.presentationKey
            if positioned && !following && anchor == nil { anchor = visibleAnchor() }
            // UIKit returns prepared as well as visible cells. Future cells read the new rows
            // from the provider, so streaming text never needs a new diffable snapshot.
            if ordered.count == next.rows.count, ordered.indices.allSatisfy({ ordered[$0].id == next.rows[$0].id }) {
                let previous = ordered
                ordered = next.rows
                // Self-sizing otherwise animates every line wrap into the next stream update.
                UIView.performWithoutAnimation {
                    var updated = false
                    for index in ordered.indices where presentationChanged || previous[index] != ordered[index] {
                        if let cell = view.cellForItem(at: IndexPath(item: index, section: 0)) {
                            configure(cell, row: ordered[index])
                            updated = true
                        }
                    }
                    if updated { view.layoutIfNeeded() }
                    settlePosition()
                }
                return
            }
            let changed = next.rows.compactMap { row -> String? in
                guard let index = indexByID[row.id], presentationChanged || ordered[index] != row else { return nil }
                return row.id
            }
            ordered = next.rows
            indexByID = Dictionary(uniqueKeysWithValues: ordered.indices.map { (ordered[$0].id, $0) })
            if let anchor, indexByID[anchor.id] == nil { self.anchor = visibleAnchor() }
            var snapshot = NSDiffableDataSourceSnapshot<Int, String>()
            snapshot.appendSections([0])
            snapshot.appendItems(ordered.map(\.id))
            snapshot.reconfigureItems(changed)
            applying = true
            dataSource.apply(snapshot, animatingDifferences: false) { [weak self] in
                guard let self else { return }
                self.applying = false
                view.layoutIfNeeded()
                if let pending = self.pendingUpdate { self.update(pending) }
                else { self.settlePosition() }
            }
        }

        func visibleAnchor() -> (id: String, distance: CGFloat)? {
            guard let view else { return nil }
            for path in view.indexPathsForVisibleItems.sorted() {
                guard let attributes = view.layoutAttributesForItem(at: path),
                      attributes.frame.maxY > view.contentOffset.y + view.adjustedContentInset.top,
                      let id = dataSource.itemIdentifier(for: path), indexByID[id] != nil else { continue }
                return (id, attributes.frame.minY - view.contentOffset.y)
            }
            return nil
        }

        func preservePosition() {
            following = false
            anchor = visibleAnchor()
            reportLatestVisibility()
        }

        func scroll(to id: String?) {
            anchor = nil
            pendingTarget = id.map(ScrollTarget.message) ?? .latest
            following = id == nil
            view?.setContentOffset(view?.contentOffset ?? .zero, animated: false)
            if let pendingUpdate { update(pendingUpdate) }
            else { settlePosition() }
            reportLatestVisibility()
        }

        func settlePosition() {
            guard let view, view.bounds.height > 0, view.bounds.width > 0,
                  !applying, pendingUpdate == nil, !adjusting, parent.ready, !ordered.isEmpty,
                  !view.isDragging, !view.isDecelerating else { return }
            adjusting = true
            defer { adjusting = false }
            if case .latest? = pendingTarget {
                pendingTarget = nil
                following = true
                anchor = nil
            } else if case .message(let target)? = pendingTarget, let path = dataSource.indexPath(for: target) {
                following = false
                view.scrollToItem(at: path, at: .top, animated: false)
                pendingTarget = nil
                positioned = true
                // The first layout still uses estimated heights. Anchor the
                // requested row, even if another cell is temporarily on top.
                anchor = (target, view.adjustedContentInset.top + 8)
                view.layoutIfNeeded()
            }
            if !positioned {
                view.scrollToItem(at: IndexPath(item: ordered.count - 1, section: 0), at: .bottom, animated: false)
                positioned = true
                anchor = nil
            } else if following {
                let bottom = view.bottomOffset
                if abs(bottom - view.contentOffset.y) > 0.5 {
                    view.setContentOffset(CGPoint(x: 0, y: bottom), animated: false)
                }
            } else if let anchor, let path = dataSource.indexPath(for: anchor.id),
                      let attributes = view.layoutAttributesForItem(at: path) {
                let minimum = -view.adjustedContentInset.top
                let y = min(view.bottomOffset, max(minimum, attributes.frame.minY - anchor.distance))
                if abs(y - view.contentOffset.y) > 0.5 { view.setContentOffset(CGPoint(x: 0, y: y), animated: false) }
            }
            reportLatestVisibility()
        }

        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            following = false
            pendingTarget = nil
            anchor = nil
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            guard positioned, !adjusting, scrollView.isDragging || scrollView.isDecelerating else { return }
            anchor = nil
            reportLatestVisibility()
            if scrollView.contentOffset.y + scrollView.adjustedContentInset.top < 180,
               parent.hasMore, !parent.loadingOlder, !requestedOlder {
                requestedOlder = true
                parent.onLoadOlder()
            }
        }

        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
            if !decelerate { finishGesture() }
        }
        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { finishGesture() }
        func scrollViewShouldScrollToTop(_ scrollView: UIScrollView) -> Bool {
            following = false
            anchor = nil
            pendingTarget = nil
            return true
        }
        func scrollViewDidScrollToTop(_ scrollView: UIScrollView) { finishGesture() }

        func finishGesture() {
            guard let view else { return }
            // An explicit jump can arrive while UIKit is still tracking a drag.
            if pendingTarget == nil {
                following = view.nearBottom
                anchor = following ? nil : visibleAnchor()
            }
            if let pendingUpdate { update(pendingUpdate) }
            else if pendingTarget != nil { settlePosition() }
            reportLatestVisibility()
        }

        // Preserving a row during expansion need not move the last message out of view.
        func reportLatestVisibility() {
            guard let view else { return }
            let value = following || view.nearBottom
            guard latestVisible != value else { return }
            latestVisible = value
            DispatchQueue.main.async { [weak self] in
                guard let self, self.latestVisible == value else { return }
                self.parent.onLatestVisibilityChanged(value)
            }
        }
    }
}

final class ChatCollectionView: UICollectionView {
    var afterLayout: (() -> Void)?
    var bottomOffset: CGFloat {
        max(-adjustedContentInset.top, contentSize.height - bounds.height + adjustedContentInset.bottom)
    }
    var nearBottom: Bool { bottomOffset - max(-adjustedContentInset.top, contentOffset.y) <= 24 }

    override func layoutSubviews() {
        super.layoutSubviews()
        afterLayout?()
    }
}
