import 'package:photocafe_windows/core/identifiers/session_id.dart';
import 'package:photocafe_windows/features/frame_catalog/domain/frame_catalog_models.dart';

enum SalesProductCode { photostrip, photobox, keychain, flipbook }

SalesProductCode salesProductForMode(KioskMode mode) => switch (mode) {
  KioskMode.classicPortrait ||
  KioskMode.classicLandscape => SalesProductCode.photostrip,
  KioskMode.classicPhotobox => SalesProductCode.photobox,
  KioskMode.keychain => SalesProductCode.keychain,
  KioskMode.flipbook => SalesProductCode.flipbook,
};

class SalesCatalogProduct {
  const SalesCatalogProduct({
    required this.code,
    required this.name,
    required this.priceVersionId,
    required this.unitPriceMinor,
  });

  final SalesProductCode code;
  final String name;
  final String priceVersionId;
  final int unitPriceMinor;

  Map<String, Object?> toJson() => {
    'code': code.name,
    'name': name,
    'priceVersionId': priceVersionId,
    'unitPriceMinor': unitPriceMinor,
    'currency': 'PHP',
  };

  static SalesCatalogProduct parse(Object? value) {
    if (value is! Map<String, Object?>) throw const FormatException();
    final code = value['code'];
    final name = value['name'];
    final priceVersionId = value['priceVersionId'];
    final price = value['unitPriceMinor'];
    if (code is! String ||
        name is! String ||
        name.trim().isEmpty ||
        priceVersionId is! String ||
        !isUuid(priceVersionId) ||
        price is! int ||
        price < 0 ||
        value['currency'] != 'PHP') {
      throw const FormatException();
    }
    final matching = SalesProductCode.values.where((item) => item.name == code);
    if (matching.length != 1) throw const FormatException();
    return SalesCatalogProduct(
      code: matching.single,
      name: name,
      priceVersionId: priceVersionId,
      unitPriceMinor: price,
    );
  }
}

class SalesCatalog {
  SalesCatalog({
    required this.generatedAt,
    required Map<SalesProductCode, SalesCatalogProduct> products,
  }) : products = Map.unmodifiable(products);

  final DateTime generatedAt;
  final Map<SalesProductCode, SalesCatalogProduct> products;

  Map<String, Object?> toJson() => {
    'generatedAt': generatedAt.toUtc().toIso8601String(),
    'products': products.values.map((product) => product.toJson()).toList(),
  };

  static SalesCatalog parse(Object? value) {
    if (value is! Map<String, Object?> ||
        value['generatedAt'] is! String ||
        value['products'] is! List) {
      throw const FormatException();
    }
    final time = DateTime.tryParse(value['generatedAt'] as String);
    if (time == null || !time.isUtc) throw const FormatException();
    final products = <SalesProductCode, SalesCatalogProduct>{};
    for (final raw in value['products'] as List) {
      final product = SalesCatalogProduct.parse(raw);
      if (products.containsKey(product.code)) throw const FormatException();
      products[product.code] = product;
    }
    return SalesCatalog(generatedAt: time, products: products);
  }
}

/// A null price version is a frozen, unresolved record, never an ingestion body.
class SalesEvent {
  const SalesEvent({
    required this.sessionId,
    required this.productCode,
    required this.priceVersionId,
    required this.quantity,
    required this.occurredAt,
  });

  final String sessionId;
  final SalesProductCode productCode;
  final String? priceVersionId;
  final int quantity;
  final DateTime occurredAt;

  Map<String, Object?> toJson() => {
    'sessionId': sessionId,
    'productCode': productCode.name,
    'priceVersionId': priceVersionId,
    'quantity': quantity,
    'occurredAt': occurredAt.toUtc().toIso8601String(),
  };

  static SalesEvent parse(Object? value) {
    if (value is! Map<String, Object?>) throw const FormatException();
    final id = value['sessionId'];
    final code = value['productCode'];
    final version = value['priceVersionId'];
    final quantity = value['quantity'];
    final rawTime = value['occurredAt'];
    if (id is! String ||
        !isUuid(id) ||
        code is! String ||
        (version != null && (version is! String || !isUuid(version))) ||
        quantity is! int ||
        quantity < 1 ||
        quantity > 10 ||
        rawTime is! String) {
      throw const FormatException();
    }
    final matching = SalesProductCode.values.where((item) => item.name == code);
    final time = DateTime.tryParse(rawTime);
    if (matching.length != 1 ||
        time == null ||
        !time.isUtc ||
        time.microsecond != 0) {
      throw const FormatException();
    }
    return SalesEvent(
      sessionId: id,
      productCode: matching.single,
      priceVersionId: version as String?,
      quantity: quantity,
      occurredAt: time,
    );
  }
}
