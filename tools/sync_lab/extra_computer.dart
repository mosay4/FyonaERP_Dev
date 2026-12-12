import 'package:fyona_flutter/core/desktop/desktop_edition.dart';
import 'package:fyona_flutter/features/core_business/data/local_directory/directory_database.dart';

void edition() => DesktopEdition.debugOverride = true;
const named = true;

CommerceIssueLine saleLine(String product, int qty, int unitMinor, String? lot) =>
    CommerceIssueLine(
      description: 'بيع', quantity: '$qty', unitMinor: unitMinor, productId: product,
      lotScans: [if (lot != null) CommerceLotScan(quantity: '$qty', lotNumber: lot)],
    );

CommerceReturnLine returnLine(String item, int qty, bool restock, String? lot) =>
    CommerceReturnLine(
      itemId: item, quantity: '$qty', restock: restock,
      lotScans: [if (lot != null) CommerceLotScan(quantity: '$qty', lotNumber: lot)],
    );
