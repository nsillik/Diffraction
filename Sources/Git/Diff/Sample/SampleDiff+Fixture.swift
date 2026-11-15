// Recorded from a real repository with `git diff -M --full-index` and the pinned flags in docs/tech-stack.md.
// Do not edit by hand: blob ids in the patch must match the base files byte for byte.
// swift-format-ignore-file

extension SampleDiff {
  /// The base commit the patch was recorded against.
  static let baseCommit = ObjectID("563e480c216e51504ac6e9aebe72e55821b80084")

  /// The working-tree patch: `Notes/todo.txt` was added with `git add -N` so it appears as a new file.
  static let patch = #"""
diff --git a/Notes/todo.txt b/Notes/todo.txt
new file mode 100644
index 0000000000000000000000000000000000000000..13eff9b6ff6d456fc346cd9ad3d239cef922ca06
--- /dev/null
+++ b/Notes/todo.txt
@@ -0,0 +1,3 @@
+- Round discounts to the currency's minor unit.
+- Decide whether tax applies before or after an amount discount.
+- Move the catalog into a JSON resource.
diff --git a/README.md b/README.md
index fe8849ef9ba3889885d19d99cb2fac14b38b095e..874abc13d8f610227ed95fd818bf8e04993e9353 100644
--- a/README.md
+++ b/README.md
@@ -6,6 +6,10 @@ A small store library used by the sample app.

 Run `swift build` in this folder.

+## Discounts
+
+A cart takes an optional `Discount`, applied before tax.
+
 ## Testing

 Run `swift test`.
diff --git a/Sources/Store/Cart.swift b/Sources/Store/Cart.swift
index fee22794f4105ab0a91d0664469fb0df1e926211..0697369dc1c79568572577fe56832258d9b8883d 100644
--- a/Sources/Store/Cart.swift
+++ b/Sources/Store/Cart.swift
@@ -27,9 +27,14 @@ struct Cart: Equatable, Sendable {
     items.removeAll { $0.sku == sku }
   }

+  /// Sets an item's quantity. A quantity of zero or less removes the item.
   mutating func setQuantity(_ quantity: Int, for sku: String) {
     guard let index = items.firstIndex(where: { $0.sku == sku }) else { return }
-    items[index].quantity = quantity
+    if quantity <= 0 {
+      items.remove(at: index)
+    } else {
+      items[index].quantity = quantity
+    }
   }

   /// The sum of every line, before tax.
@@ -49,12 +54,13 @@ struct Cart: Equatable, Sendable {
     items.first { $0.sku == sku }
   }

-  /// Tax is charged on the subtotal at a flat rate.
-  func tax(rate: Decimal) -> Decimal {
-    subtotal * rate
+  /// Tax is charged on the discounted subtotal at a flat rate.
+  func tax(rate: Decimal, discount: Discount = .none) -> Decimal {
+    discount.apply(to: subtotal) * rate
   }

-  func total(taxRate: Decimal) -> Decimal {
-    subtotal + tax(rate: taxRate)
+  func total(taxRate: Decimal, discount: Discount = .none) -> Decimal {
+    let discounted = discount.apply(to: subtotal)
+    return discounted + discounted * taxRate
   }
 }
diff --git a/Sources/Store/Catalog.swift b/Sources/Store/Catalog.swift
index fbb47f8544c792e007de6861b226db63ff1dce34..a57f303f8d321f8c8083c60d702d4fcb9dc540c9 100644
--- a/Sources/Store/Catalog.swift
+++ b/Sources/Store/Catalog.swift
@@ -7,6 +7,7 @@ enum Catalog {
     var name: String
     var price: Decimal
     var stock: Int
+    var isFeatured = false
   }

   static let products: [Product] = [
@@ -553,8 +554,8 @@ enum Catalog {
     Product(
       sku: "SKU-0091",
       name: "Ash Desk",
-      price: 374.50,
-      stock: 5
+      price: 129.00,
+      stock: 0
     ),
     Product(
       sku: "SKU-0092",
@@ -1096,6 +1097,10 @@ enum Catalog {
     products.first { $0.sku == sku }
   }

+  static var featured: [Product] {
+    products.filter(\.isFeatured)
+  }
+
   static var inStock: [Product] {
     products.filter { $0.stock > 0 }
   }
diff --git a/Sources/Store/Discount.swift b/Sources/Store/Discount.swift
new file mode 100644
index 0000000000000000000000000000000000000000..d1ead1f2e1f8a73198942dc4d117ceccff070ee9
--- /dev/null
+++ b/Sources/Store/Discount.swift
@@ -0,0 +1,19 @@
+import Foundation
+
+/// A reduction applied to a cart's subtotal before tax.
+enum Discount: Equatable, Sendable {
+  case none
+  case percent(Decimal)
+  case amount(Decimal)
+
+  func apply(to subtotal: Decimal) -> Decimal {
+    switch self {
+    case .none:
+      return subtotal
+    case let .percent(percent):
+      return subtotal - subtotal * percent / 100
+    case let .amount(amount):
+      return max(0, subtotal - amount)
+    }
+  }
+}
diff --git a/Sources/Store/Legacy.swift b/Sources/Store/Legacy.swift
deleted file mode 100644
index 8cfe62e65f119ea079c37ab9e2a9237a7086ae95..0000000000000000000000000000000000000000
--- a/Sources/Store/Legacy.swift
+++ /dev/null
@@ -1,10 +0,0 @@
-import Foundation
-
-// Kept for the 1.x API. Remove once every client is on 2.0.
-@available(*, deprecated, renamed: "Cart")
-typealias Basket = Cart
-
-@available(*, deprecated, message: "Use Cart.total(taxRate:)")
-func basketTotal(_ basket: Basket) -> Decimal {
-  basket.total(taxRate: 0)
-}
diff --git a/Sources/Store/Formatter.swift b/Sources/Store/PriceFormatter.swift
similarity index 65%
rename from Sources/Store/Formatter.swift
rename to Sources/Store/PriceFormatter.swift
index 3935124702a57e7e9ce6ff84871339db899a5f3c..fad2a40dfa95f274837a7ad6225296e75de2e439 100644
--- a/Sources/Store/Formatter.swift
+++ b/Sources/Store/PriceFormatter.swift
@@ -1,8 +1,8 @@
 import Foundation

-enum Formatter {
+enum PriceFormatter {
   static func price(_ value: Decimal, currency: String) -> String {
-    value.formatted(.currency(code: currency))
+    value.formatted(.currency(code: currency).precision(.fractionLength(2)))
   }

   static func quantity(_ value: Int) -> String {
diff --git a/logo.png b/logo.png
index c8b49c8cd518e58491924bfc364ff26e01a85009..991c98a05128d446b067c2ae39bd7dff0a11686a 100644
Binary files a/logo.png and b/logo.png differ
diff --git a/scripts/build.sh b/scripts/build.sh
old mode 100644
new mode 100755

"""#

  /// The base version of every text file the patch changes, by path.
  static let baseFiles: [String: String] = [
    "README.md": #"""
# Store

A small store library used by the sample app.

## Building

Run `swift build` in this folder.

## Testing

Run `swift test`.

"""#,
    "Sources/Store/Cart.swift": #"""
import Foundation

/// A shopping cart that holds line items and computes totals.
struct Cart: Equatable, Sendable {
  struct Item: Equatable, Sendable, Identifiable {
    var id: String { sku }
    var sku: String
    var name: String
    var unitPrice: Decimal
    var quantity: Int
  }

  private(set) var items: [Item] = []

  var isEmpty: Bool { items.isEmpty }

  /// Adds an item, or increases its quantity if the cart already has it.
  mutating func add(_ item: Item) {
    if let index = items.firstIndex(where: { $0.sku == item.sku }) {
      items[index].quantity += item.quantity
    } else {
      items.append(item)
    }
  }

  mutating func remove(sku: String) {
    items.removeAll { $0.sku == sku }
  }

  mutating func setQuantity(_ quantity: Int, for sku: String) {
    guard let index = items.firstIndex(where: { $0.sku == sku }) else { return }
    items[index].quantity = quantity
  }

  /// The sum of every line, before tax.
  var subtotal: Decimal {
    items.reduce(0) { $0 + $1.unitPrice * Decimal($1.quantity) }
  }

  var itemCount: Int {
    items.reduce(0) { $0 + $1.quantity }
  }

  func contains(sku: String) -> Bool {
    items.contains { $0.sku == sku }
  }

  func item(sku: String) -> Item? {
    items.first { $0.sku == sku }
  }

  /// Tax is charged on the subtotal at a flat rate.
  func tax(rate: Decimal) -> Decimal {
    subtotal * rate
  }

  func total(taxRate: Decimal) -> Decimal {
    subtotal + tax(rate: taxRate)
  }
}

"""#,
    "Sources/Store/Catalog.swift": #"""
import Foundation

/// The store's product catalog. Generated; edit the source spreadsheet instead.
enum Catalog {
  struct Product: Equatable, Sendable {
    var sku: String
    var name: String
    var price: Decimal
    var stock: Int
  }

  static let products: [Product] = [
    Product(
      sku: "SKU-0001",
      name: "Pine Shelf",
      price: 413.99,
      stock: 3
    ),
    Product(
      sku: "SKU-0002",
      name: "Maple Frame",
      price: 105.50,
      stock: 37
    ),
    Product(
      sku: "SKU-0003",
      name: "Oak Frame",
      price: 228.00,
      stock: 5
    ),
    Product(
      sku: "SKU-0004",
      name: "Ash Cabinet",
      price: 80.00,
      stock: 5
    ),
    Product(
      sku: "SKU-0005",
      name: "Teak Cabinet",
      price: 69.99,
      stock: 7
    ),
    Product(
      sku: "SKU-0006",
      name: "Birch Tray",
      price: 72.99,
      stock: 37
    ),
    Product(
      sku: "SKU-0007",
      name: "Ash Chair",
      price: 235.00,
      stock: 35
    ),
    Product(
      sku: "SKU-0008",
      name: "Walnut Stool",
      price: 438.00,
      stock: 34
    ),
    Product(
      sku: "SKU-0009",
      name: "Maple Tray",
      price: 324.99,
      stock: 11
    ),
    Product(
      sku: "SKU-0010",
      name: "Maple Tray",
      price: 593.99,
      stock: 12
    ),
    Product(
      sku: "SKU-0011",
      name: "Pine Table",
      price: 569.99,
      stock: 4
    ),
    Product(
      sku: "SKU-0012",
      name: "Cherry Chair",
      price: 642.00,
      stock: 31
    ),
    Product(
      sku: "SKU-0013",
      name: "Teak Cabinet",
      price: 804.50,
      stock: 29
    ),
    Product(
      sku: "SKU-0014",
      name: "Cherry Lamp",
      price: 379.50,
      stock: 15
    ),
    Product(
      sku: "SKU-0015",
      name: "Walnut Desk",
      price: 92.99,
      stock: 19
    ),
    Product(
      sku: "SKU-0016",
      name: "Teak Lamp",
      price: 360.99,
      stock: 28
    ),
    Product(
      sku: "SKU-0017",
      name: "Cedar Tray",
      price: 83.00,
      stock: 32
    ),
    Product(
      sku: "SKU-0018",
      name: "Ash Shelf",
      price: 784.50,
      stock: 9
    ),
    Product(
      sku: "SKU-0019",
      name: "Elm Cabinet",
      price: 49.99,
      stock: 4
    ),
    Product(
      sku: "SKU-0020",
      name: "Teak Tray",
      price: 817.50,
      stock: 21
    ),
    Product(
      sku: "SKU-0021",
      name: "Pine Tray",
      price: 517.99,
      stock: 29
    ),
    Product(
      sku: "SKU-0022",
      name: "Maple Table",
      price: 285.50,
      stock: 4
    ),
    Product(
      sku: "SKU-0023",
      name: "Oak Stool",
      price: 671.99,
      stock: 28
    ),
    Product(
      sku: "SKU-0024",
      name: "Cedar Cabinet",
      price: 693.50,
      stock: 1
    ),
    Product(
      sku: "SKU-0025",
      name: "Elm Bench",
      price: 181.99,
      stock: 7
    ),
    Product(
      sku: "SKU-0026",
      name: "Elm Chair",
      price: 232.50,
      stock: 8
    ),
    Product(
      sku: "SKU-0027",
      name: "Birch Cabinet",
      price: 409.50,
      stock: 5
    ),
    Product(
      sku: "SKU-0028",
      name: "Walnut Lamp",
      price: 420.99,
      stock: 17
    ),
    Product(
      sku: "SKU-0029",
      name: "Walnut Cabinet",
      price: 893.99,
      stock: 17
    ),
    Product(
      sku: "SKU-0030",
      name: "Ash Bench",
      price: 708.50,
      stock: 14
    ),
    Product(
      sku: "SKU-0031",
      name: "Walnut Table",
      price: 189.00,
      stock: 14
    ),
    Product(
      sku: "SKU-0032",
      name: "Birch Chair",
      price: 505.99,
      stock: 11
    ),
    Product(
      sku: "SKU-0033",
      name: "Cedar Stool",
      price: 13.00,
      stock: 26
    ),
    Product(
      sku: "SKU-0034",
      name: "Teak Bench",
      price: 633.99,
      stock: 20
    ),
    Product(
      sku: "SKU-0035",
      name: "Walnut Frame",
      price: 641.99,
      stock: 3
    ),
    Product(
      sku: "SKU-0036",
      name: "Elm Frame",
      price: 410.50,
      stock: 25
    ),
    Product(
      sku: "SKU-0037",
      name: "Ash Table",
      price: 502.99,
      stock: 25
    ),
    Product(
      sku: "SKU-0038",
      name: "Oak Desk",
      price: 77.00,
      stock: 28
    ),
    Product(
      sku: "SKU-0039",
      name: "Walnut Table",
      price: 357.99,
      stock: 3
    ),
    Product(
      sku: "SKU-0040",
      name: "Maple Chair",
      price: 589.00,
      stock: 34
    ),
    Product(
      sku: "SKU-0041",
      name: "Maple Bench",
      price: 637.00,
      stock: 4
    ),
    Product(
      sku: "SKU-0042",
      name: "Birch Tray",
      price: 394.00,
      stock: 40
    ),
    Product(
      sku: "SKU-0043",
      name: "Cedar Bench",
      price: 625.50,
      stock: 30
    ),
    Product(
      sku: "SKU-0044",
      name: "Maple Table",
      price: 878.50,
      stock: 29
    ),
    Product(
      sku: "SKU-0045",
      name: "Elm Lamp",
      price: 328.00,
      stock: 9
    ),
    Product(
      sku: "SKU-0046",
      name: "Maple Bench",
      price: 767.50,
      stock: 30
    ),
    Product(
      sku: "SKU-0047",
      name: "Walnut Frame",
      price: 32.00,
      stock: 33
    ),
    Product(
      sku: "SKU-0048",
      name: "Pine Shelf",
      price: 715.99,
      stock: 1
    ),
    Product(
      sku: "SKU-0049",
      name: "Teak Stool",
      price: 667.00,
      stock: 16
    ),
    Product(
      sku: "SKU-0050",
      name: "Teak Bench",
      price: 180.50,
      stock: 14
    ),
    Product(
      sku: "SKU-0051",
      name: "Teak Frame",
      price: 806.99,
      stock: 21
    ),
    Product(
      sku: "SKU-0052",
      name: "Birch Tray",
      price: 839.00,
      stock: 15
    ),
    Product(
      sku: "SKU-0053",
      name: "Ash Desk",
      price: 213.99,
      stock: 31
    ),
    Product(
      sku: "SKU-0054",
      name: "Pine Chair",
      price: 37.50,
      stock: 30
    ),
    Product(
      sku: "SKU-0055",
      name: "Cedar Desk",
      price: 718.99,
      stock: 22
    ),
    Product(
      sku: "SKU-0056",
      name: "Elm Bench",
      price: 382.00,
      stock: 14
    ),
    Product(
      sku: "SKU-0057",
      name: "Maple Desk",
      price: 490.00,
      stock: 21
    ),
    Product(
      sku: "SKU-0058",
      name: "Birch Lamp",
      price: 648.99,
      stock: 0
    ),
    Product(
      sku: "SKU-0059",
      name: "Elm Bench",
      price: 827.99,
      stock: 5
    ),
    Product(
      sku: "SKU-0060",
      name: "Maple Cabinet",
      price: 810.99,
      stock: 12
    ),
    Product(
      sku: "SKU-0061",
      name: "Elm Shelf",
      price: 453.99,
      stock: 21
    ),
    Product(
      sku: "SKU-0062",
      name: "Maple Cabinet",
      price: 483.50,
      stock: 5
    ),
    Product(
      sku: "SKU-0063",
      name: "Walnut Shelf",
      price: 139.00,
      stock: 9
    ),
    Product(
      sku: "SKU-0064",
      name: "Cherry Lamp",
      price: 834.99,
      stock: 9
    ),
    Product(
      sku: "SKU-0065",
      name: "Cherry Tray",
      price: 494.99,
      stock: 22
    ),
    Product(
      sku: "SKU-0066",
      name: "Walnut Frame",
      price: 570.00,
      stock: 1
    ),
    Product(
      sku: "SKU-0067",
      name: "Oak Table",
      price: 548.99,
      stock: 8
    ),
    Product(
      sku: "SKU-0068",
      name: "Ash Desk",
      price: 854.00,
      stock: 1
    ),
    Product(
      sku: "SKU-0069",
      name: "Cedar Desk",
      price: 308.99,
      stock: 15
    ),
    Product(
      sku: "SKU-0070",
      name: "Cherry Bench",
      price: 274.99,
      stock: 26
    ),
    Product(
      sku: "SKU-0071",
      name: "Walnut Chair",
      price: 766.50,
      stock: 29
    ),
    Product(
      sku: "SKU-0072",
      name: "Cherry Frame",
      price: 439.99,
      stock: 8
    ),
    Product(
      sku: "SKU-0073",
      name: "Teak Shelf",
      price: 545.99,
      stock: 1
    ),
    Product(
      sku: "SKU-0074",
      name: "Elm Shelf",
      price: 632.00,
      stock: 9
    ),
    Product(
      sku: "SKU-0075",
      name: "Walnut Shelf",
      price: 493.99,
      stock: 7
    ),
    Product(
      sku: "SKU-0076",
      name: "Teak Chair",
      price: 342.99,
      stock: 33
    ),
    Product(
      sku: "SKU-0077",
      name: "Teak Frame",
      price: 503.00,
      stock: 35
    ),
    Product(
      sku: "SKU-0078",
      name: "Oak Desk",
      price: 204.50,
      stock: 2
    ),
    Product(
      sku: "SKU-0079",
      name: "Maple Frame",
      price: 472.99,
      stock: 1
    ),
    Product(
      sku: "SKU-0080",
      name: "Maple Lamp",
      price: 342.99,
      stock: 32
    ),
    Product(
      sku: "SKU-0081",
      name: "Cherry Frame",
      price: 213.99,
      stock: 17
    ),
    Product(
      sku: "SKU-0082",
      name: "Elm Frame",
      price: 555.50,
      stock: 32
    ),
    Product(
      sku: "SKU-0083",
      name: "Birch Frame",
      price: 274.99,
      stock: 12
    ),
    Product(
      sku: "SKU-0084",
      name: "Elm Shelf",
      price: 435.00,
      stock: 25
    ),
    Product(
      sku: "SKU-0085",
      name: "Elm Bench",
      price: 83.99,
      stock: 15
    ),
    Product(
      sku: "SKU-0086",
      name: "Ash Table",
      price: 226.99,
      stock: 19
    ),
    Product(
      sku: "SKU-0087",
      name: "Maple Shelf",
      price: 742.99,
      stock: 23
    ),
    Product(
      sku: "SKU-0088",
      name: "Walnut Stool",
      price: 149.50,
      stock: 14
    ),
    Product(
      sku: "SKU-0089",
      name: "Maple Cabinet",
      price: 507.00,
      stock: 14
    ),
    Product(
      sku: "SKU-0090",
      name: "Walnut Cabinet",
      price: 536.50,
      stock: 21
    ),
    Product(
      sku: "SKU-0091",
      name: "Ash Desk",
      price: 374.50,
      stock: 5
    ),
    Product(
      sku: "SKU-0092",
      name: "Pine Chair",
      price: 355.99,
      stock: 29
    ),
    Product(
      sku: "SKU-0093",
      name: "Elm Chair",
      price: 402.50,
      stock: 33
    ),
    Product(
      sku: "SKU-0094",
      name: "Cherry Stool",
      price: 533.00,
      stock: 7
    ),
    Product(
      sku: "SKU-0095",
      name: "Birch Table",
      price: 95.50,
      stock: 17
    ),
    Product(
      sku: "SKU-0096",
      name: "Oak Shelf",
      price: 285.00,
      stock: 27
    ),
    Product(
      sku: "SKU-0097",
      name: "Cedar Cabinet",
      price: 161.99,
      stock: 32
    ),
    Product(
      sku: "SKU-0098",
      name: "Cherry Lamp",
      price: 726.50,
      stock: 5
    ),
    Product(
      sku: "SKU-0099",
      name: "Cedar Chair",
      price: 827.99,
      stock: 11
    ),
    Product(
      sku: "SKU-0100",
      name: "Ash Table",
      price: 284.00,
      stock: 40
    ),
    Product(
      sku: "SKU-0101",
      name: "Maple Stool",
      price: 94.99,
      stock: 14
    ),
    Product(
      sku: "SKU-0102",
      name: "Maple Stool",
      price: 892.00,
      stock: 29
    ),
    Product(
      sku: "SKU-0103",
      name: "Oak Bench",
      price: 575.50,
      stock: 17
    ),
    Product(
      sku: "SKU-0104",
      name: "Cherry Shelf",
      price: 53.99,
      stock: 15
    ),
    Product(
      sku: "SKU-0105",
      name: "Maple Shelf",
      price: 277.00,
      stock: 11
    ),
    Product(
      sku: "SKU-0106",
      name: "Birch Stool",
      price: 652.50,
      stock: 33
    ),
    Product(
      sku: "SKU-0107",
      name: "Birch Stool",
      price: 465.99,
      stock: 11
    ),
    Product(
      sku: "SKU-0108",
      name: "Cedar Bench",
      price: 831.00,
      stock: 16
    ),
    Product(
      sku: "SKU-0109",
      name: "Oak Chair",
      price: 27.99,
      stock: 32
    ),
    Product(
      sku: "SKU-0110",
      name: "Teak Desk",
      price: 535.50,
      stock: 15
    ),
    Product(
      sku: "SKU-0111",
      name: "Elm Table",
      price: 683.99,
      stock: 27
    ),
    Product(
      sku: "SKU-0112",
      name: "Elm Frame",
      price: 863.50,
      stock: 32
    ),
    Product(
      sku: "SKU-0113",
      name: "Cedar Desk",
      price: 244.50,
      stock: 12
    ),
    Product(
      sku: "SKU-0114",
      name: "Walnut Cabinet",
      price: 364.00,
      stock: 8
    ),
    Product(
      sku: "SKU-0115",
      name: "Oak Table",
      price: 649.99,
      stock: 16
    ),
    Product(
      sku: "SKU-0116",
      name: "Ash Shelf",
      price: 65.00,
      stock: 24
    ),
    Product(
      sku: "SKU-0117",
      name: "Teak Stool",
      price: 622.00,
      stock: 18
    ),
    Product(
      sku: "SKU-0118",
      name: "Oak Lamp",
      price: 198.00,
      stock: 17
    ),
    Product(
      sku: "SKU-0119",
      name: "Elm Chair",
      price: 278.50,
      stock: 21
    ),
    Product(
      sku: "SKU-0120",
      name: "Teak Bench",
      price: 259.00,
      stock: 19
    ),
    Product(
      sku: "SKU-0121",
      name: "Birch Bench",
      price: 196.00,
      stock: 21
    ),
    Product(
      sku: "SKU-0122",
      name: "Ash Table",
      price: 495.50,
      stock: 32
    ),
    Product(
      sku: "SKU-0123",
      name: "Birch Desk",
      price: 525.00,
      stock: 5
    ),
    Product(
      sku: "SKU-0124",
      name: "Cedar Table",
      price: 156.50,
      stock: 37
    ),
    Product(
      sku: "SKU-0125",
      name: "Oak Cabinet",
      price: 32.50,
      stock: 19
    ),
    Product(
      sku: "SKU-0126",
      name: "Birch Table",
      price: 608.99,
      stock: 9
    ),
    Product(
      sku: "SKU-0127",
      name: "Cherry Cabinet",
      price: 791.50,
      stock: 31
    ),
    Product(
      sku: "SKU-0128",
      name: "Walnut Stool",
      price: 750.99,
      stock: 9
    ),
    Product(
      sku: "SKU-0129",
      name: "Oak Frame",
      price: 651.50,
      stock: 32
    ),
    Product(
      sku: "SKU-0130",
      name: "Walnut Frame",
      price: 779.99,
      stock: 36
    ),
    Product(
      sku: "SKU-0131",
      name: "Oak Tray",
      price: 826.99,
      stock: 14
    ),
    Product(
      sku: "SKU-0132",
      name: "Maple Chair",
      price: 51.00,
      stock: 40
    ),
    Product(
      sku: "SKU-0133",
      name: "Pine Table",
      price: 394.50,
      stock: 35
    ),
    Product(
      sku: "SKU-0134",
      name: "Oak Chair",
      price: 650.99,
      stock: 15
    ),
    Product(
      sku: "SKU-0135",
      name: "Elm Stool",
      price: 12.50,
      stock: 4
    ),
    Product(
      sku: "SKU-0136",
      name: "Teak Frame",
      price: 103.99,
      stock: 33
    ),
    Product(
      sku: "SKU-0137",
      name: "Maple Lamp",
      price: 267.00,
      stock: 16
    ),
    Product(
      sku: "SKU-0138",
      name: "Birch Desk",
      price: 245.99,
      stock: 29
    ),
    Product(
      sku: "SKU-0139",
      name: "Elm Cabinet",
      price: 87.50,
      stock: 18
    ),
    Product(
      sku: "SKU-0140",
      name: "Oak Tray",
      price: 656.99,
      stock: 12
    ),
    Product(
      sku: "SKU-0141",
      name: "Maple Tray",
      price: 159.50,
      stock: 16
    ),
    Product(
      sku: "SKU-0142",
      name: "Cedar Tray",
      price: 590.00,
      stock: 0
    ),
    Product(
      sku: "SKU-0143",
      name: "Elm Chair",
      price: 506.50,
      stock: 6
    ),
    Product(
      sku: "SKU-0144",
      name: "Birch Lamp",
      price: 306.99,
      stock: 33
    ),
    Product(
      sku: "SKU-0145",
      name: "Cedar Lamp",
      price: 486.50,
      stock: 7
    ),
    Product(
      sku: "SKU-0146",
      name: "Teak Desk",
      price: 328.00,
      stock: 30
    ),
    Product(
      sku: "SKU-0147",
      name: "Oak Stool",
      price: 478.00,
      stock: 32
    ),
    Product(
      sku: "SKU-0148",
      name: "Elm Stool",
      price: 405.00,
      stock: 13
    ),
    Product(
      sku: "SKU-0149",
      name: "Maple Tray",
      price: 101.00,
      stock: 33
    ),
    Product(
      sku: "SKU-0150",
      name: "Cedar Bench",
      price: 144.99,
      stock: 40
    ),
    Product(
      sku: "SKU-0151",
      name: "Teak Stool",
      price: 124.99,
      stock: 23
    ),
    Product(
      sku: "SKU-0152",
      name: "Birch Lamp",
      price: 506.50,
      stock: 1
    ),
    Product(
      sku: "SKU-0153",
      name: "Walnut Chair",
      price: 512.99,
      stock: 28
    ),
    Product(
      sku: "SKU-0154",
      name: "Ash Stool",
      price: 753.00,
      stock: 26
    ),
    Product(
      sku: "SKU-0155",
      name: "Pine Cabinet",
      price: 332.00,
      stock: 21
    ),
    Product(
      sku: "SKU-0156",
      name: "Oak Bench",
      price: 777.50,
      stock: 25
    ),
    Product(
      sku: "SKU-0157",
      name: "Maple Desk",
      price: 739.00,
      stock: 18
    ),
    Product(
      sku: "SKU-0158",
      name: "Cedar Bench",
      price: 75.50,
      stock: 24
    ),
    Product(
      sku: "SKU-0159",
      name: "Cherry Table",
      price: 378.50,
      stock: 17
    ),
    Product(
      sku: "SKU-0160",
      name: "Oak Stool",
      price: 113.00,
      stock: 18
    ),
    Product(
      sku: "SKU-0161",
      name: "Walnut Desk",
      price: 281.50,
      stock: 32
    ),
    Product(
      sku: "SKU-0162",
      name: "Pine Desk",
      price: 800.50,
      stock: 27
    ),
    Product(
      sku: "SKU-0163",
      name: "Oak Cabinet",
      price: 576.99,
      stock: 13
    ),
    Product(
      sku: "SKU-0164",
      name: "Maple Chair",
      price: 758.50,
      stock: 28
    ),
    Product(
      sku: "SKU-0165",
      name: "Cherry Shelf",
      price: 668.50,
      stock: 31
    ),
    Product(
      sku: "SKU-0166",
      name: "Oak Frame",
      price: 139.00,
      stock: 30
    ),
    Product(
      sku: "SKU-0167",
      name: "Ash Bench",
      price: 297.50,
      stock: 16
    ),
    Product(
      sku: "SKU-0168",
      name: "Cedar Cabinet",
      price: 680.00,
      stock: 19
    ),
    Product(
      sku: "SKU-0169",
      name: "Elm Frame",
      price: 693.50,
      stock: 7
    ),
    Product(
      sku: "SKU-0170",
      name: "Walnut Shelf",
      price: 85.00,
      stock: 32
    ),
    Product(
      sku: "SKU-0171",
      name: "Elm Frame",
      price: 234.50,
      stock: 21
    ),
    Product(
      sku: "SKU-0172",
      name: "Elm Cabinet",
      price: 151.99,
      stock: 12
    ),
    Product(
      sku: "SKU-0173",
      name: "Birch Table",
      price: 187.50,
      stock: 35
    ),
    Product(
      sku: "SKU-0174",
      name: "Maple Bench",
      price: 253.50,
      stock: 16
    ),
    Product(
      sku: "SKU-0175",
      name: "Cherry Desk",
      price: 29.99,
      stock: 26
    ),
    Product(
      sku: "SKU-0176",
      name: "Ash Cabinet",
      price: 772.99,
      stock: 13
    ),
    Product(
      sku: "SKU-0177",
      name: "Ash Stool",
      price: 355.00,
      stock: 31
    ),
    Product(
      sku: "SKU-0178",
      name: "Cedar Tray",
      price: 377.00,
      stock: 32
    ),
    Product(
      sku: "SKU-0179",
      name: "Teak Desk",
      price: 103.50,
      stock: 15
    ),
    Product(
      sku: "SKU-0180",
      name: "Ash Cabinet",
      price: 670.50,
      stock: 27
    ),
  ]

  static func product(sku: String) -> Product? {
    products.first { $0.sku == sku }
  }

  static var inStock: [Product] {
    products.filter { $0.stock > 0 }
  }
}

"""#,
    "Sources/Store/Formatter.swift": #"""
import Foundation

enum Formatter {
  static func price(_ value: Decimal, currency: String) -> String {
    value.formatted(.currency(code: currency))
  }

  static func quantity(_ value: Int) -> String {
    value == 1 ? "1 item" : "\(value) items"
  }
}

"""#,
    "Sources/Store/Legacy.swift": #"""
import Foundation

// Kept for the 1.x API. Remove once every client is on 2.0.
@available(*, deprecated, renamed: "Cart")
typealias Basket = Cart

@available(*, deprecated, message: "Use Cart.total(taxRate:)")
func basketTotal(_ basket: Basket) -> Decimal {
  basket.total(taxRate: 0)
}

"""#,
    "scripts/build.sh": #"""
#!/bin/sh
set -eu
swift build -c release

"""#,
  ]
}
