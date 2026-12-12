import 'package:fyona_flutter/features/core_business/data/local_directory/directory_database.dart';

void edition() {}
const named = false;

CommerceIssueLine saleLine(String product, int qty, int unitMinor, String? lot) =>
    CommerceIssueLine(description: 'بيع', quantity: '$qty', unitMinor: unitMinor, productId: product);

CommerceReturnLine returnLine(String item, int qty, bool restock, String? lot) =>
    CommerceReturnLine(itemId: item, quantity: '$qty', restock: restock);
