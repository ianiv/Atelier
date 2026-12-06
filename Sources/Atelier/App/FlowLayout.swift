import SwiftUI

/// Lays its subviews out in rows, left to right in their order, wrapping to the width it's given;
/// each row is as tall as its tallest subview, with the others centred in it. A subview wider than
/// the row is given the row's width.
///
/// Subviews marked `flowTrailing()` are one group that ends the last row, right-aligned: beside the
/// others when the whole group fits there, else on rows of its own. A `flowFlexible(minWidth:)`
/// subview wraps as if it were `minWidth` wide, however wide its content, and grows into its row's
/// spare room up to its ideal width, so where rows break never depends on what it shows; ending the row the trailing group
/// shares, it sits against that group, where a Spacer before it would put it in an HStack.
///
/// Put those marks outermost on the subview: one set inside a geometry modifier
/// (`onGeometryChange`) doesn't reach the layout.
///
/// Accessibility and focus follow the subviews' order, which the rows keep.
struct FlowLayout: Layout {
  var spacing: CGFloat
  var lineSpacing: CGFloat
  /// The least room between the leading subviews and the trailing group on the row they share.
  var trailingGap: CGFloat
  /// Proposed less than its widest subview, it still asks for that subview's width (or its
  /// `flowFlexible` minimum), so a bar of fixed-size controls never pushes past its container:
  /// the container goes no narrower. Off, it takes the width proposed.
  var holdsWidestSubview: Bool

  init(spacing: CGFloat, lineSpacing: CGFloat? = nil, trailingGap: CGFloat? = nil, holdsWidestSubview: Bool = true) {
    self.spacing = spacing
    self.lineSpacing = lineSpacing ?? spacing
    self.trailingGap = trailingGap ?? spacing
    self.holdsWidestSubview = holdsWidestSubview
  }

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
    let items = items(subviews)
    // The width it will be placed at, so the rows measured here are the rows placed.
    var available = proposal.width ?? .infinity
    if holdsWidestSubview { available = max(available, items.map(\.breakWidth).max() ?? 0) }
    let rows = rows(width: available, items: items)
    let natural = rows.map(\.idealWidth).max() ?? 0
    // A trailing group sits at the right edge of the width it's given, so it takes all of it.
    let width = available.isFinite ? (items.contains(where: \.trailing) ? available : min(natural, available)) : natural
    let height = rows.map(\.height).reduce(0, +) + lineSpacing * CGFloat(max(rows.count - 1, 0))
    return CGSize(width: width, height: height)
  }

  func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
    var y = bounds.minY
    for row in rows(width: bounds.width, items: items(subviews)) {
      let spare = max(0, bounds.width - row.breakWidth)
      var widths = Dictionary(uniqueKeysWithValues: (row.leading + row.trailing).map { ($0.index, min($0.ideal.width, bounds.width)) })
      var left = spare
      for item in row.leading where item.flexible {
        let width = min(item.ideal.width, item.breakWidth + left, bounds.width)
        left -= max(0, width - item.breakWidth)
        widths[item.index] = width
      }
      func place(_ item: Item, x: CGFloat) {
        let width = widths[item.index] ?? item.ideal.width
        subviews[item.index].place(
          at: CGPoint(x: x, y: y + (row.height - item.ideal.height) / 2), proposal: ProposedViewSize(width: width, height: item.ideal.height))
      }
      // The trailing group and, on a row it shares, the flexible subviews just before it, from the right.
      let hugging = row.trailing.isEmpty ? [] : Array(row.leading.reversed().prefix(while: \.flexible))
      var x = bounds.maxX
      for item in Array(row.trailing.reversed()) + hugging {
        x -= widths[item.index] ?? 0
        place(item, x: x)
        x -= spacing
      }
      x = bounds.minX
      for item in row.leading.dropLast(hugging.count) {
        place(item, x: x)
        x += (widths[item.index] ?? 0) + spacing
      }
      y += row.height + lineSpacing
    }
  }

  private struct Item {
    let index: Int
    let ideal: CGSize
    /// The width it wraps at: its ideal, or a flexible subview's minimum, whatever its ideal.
    let breakWidth: CGFloat
    let flexible: Bool
    let trailing: Bool
  }

  private struct Row {
    var leading: [Item] = []
    var trailing: [Item] = []
    let spacing: CGFloat
    let trailingGap: CGFloat

    var isEmpty: Bool { leading.isEmpty && trailing.isEmpty }
    var height: CGFloat { (leading + trailing).map(\.ideal.height).max() ?? 0 }
    var breakWidth: CGFloat { width(\.breakWidth) }
    var idealWidth: CGFloat { width(\.ideal.width) }

    private func width(_ width: KeyPath<Item, CGFloat>) -> CGFloat {
      func run(_ items: [Item]) -> CGFloat {
        items.map { $0[keyPath: width] }.reduce(0, +) + spacing * CGFloat(max(items.count - 1, 0))
      }
      let gap = leading.isEmpty || trailing.isEmpty ? 0 : trailingGap
      return run(leading) + gap + run(trailing)
    }
  }

  private func items(_ subviews: Subviews) -> [Item] {
    subviews.indices.map { index in
      let subview = subviews[index]
      let ideal = subview.sizeThatFits(.unspecified)
      let minimum = subview[FlowFlexibleKey.self]
      return Item(
        index: index, ideal: ideal, breakWidth: minimum ?? ideal.width, flexible: minimum != nil,
        trailing: subview[FlowTrailingKey.self])
    }
  }

  private func rows(width: CGFloat, items: [Item]) -> [Row] {
    func flow(_ items: [Item], into keyPath: WritableKeyPath<Row, [Item]>) -> [Row] {
      var rows: [Row] = []
      var row = Row(spacing: spacing, trailingGap: trailingGap)
      for item in items {
        var wider = row
        wider[keyPath: keyPath].append(item)
        if !row.isEmpty, wider.breakWidth > width {
          rows.append(row)
          row = Row(spacing: spacing, trailingGap: trailingGap)
          row[keyPath: keyPath].append(item)
        } else {
          row = wider
        }
      }
      if !row.isEmpty { rows.append(row) }
      return rows
    }
    var rows = flow(items.filter { !$0.trailing }, into: \.leading)
    let trailing = flow(items.filter(\.trailing), into: \.trailing)
    if trailing.count == 1, let last = rows.last {
      var shared = last
      shared.trailing = trailing[0].trailing
      if shared.breakWidth <= width {
        rows[rows.count - 1] = shared
        return rows
      }
    }
    return rows + trailing
  }
}

private nonisolated struct FlowTrailingKey: LayoutValueKey {
  static let defaultValue = false
}

private nonisolated struct FlowFlexibleKey: LayoutValueKey {
  static let defaultValue: CGFloat? = nil
}

extension View {
  /// In a `FlowLayout`, puts this subview in the group that ends the last row, right-aligned.
  func flowTrailing() -> some View {
    layoutValue(key: FlowTrailingKey.self, value: true)
  }

  /// In a `FlowLayout`, wraps this subview as if it were `minWidth` wide and lets it grow into its
  /// row's spare room up to its ideal width.
  func flowFlexible(minWidth: CGFloat) -> some View {
    layoutValue(key: FlowFlexibleKey.self, value: minWidth)
  }
}
