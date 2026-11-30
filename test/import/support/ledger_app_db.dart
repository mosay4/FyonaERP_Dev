// Databases of accounting apps built around a CHART OF ACCOUNTS (owner,
// 30-11: such a file gave its products only). Made-up names and numbers;
// the table and column layout is the one those apps use.
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Future<void> _run(String path, List<String> sql) async {
  final db = await databaseFactoryFfi.openDatabase(path);
  try {
    for (final q in sql) {
      await db.execute(q);
    }
  } finally {
    await db.close();
  }
}

/// A phone ledger app (Arabic): accounts sorted into «boxes» (العملاء،
/// الموردين، الصناديق والبنوك…), a journal of له / عليه (for_him /
/// on_him), items with their units, and invoices with their lines. The
/// app keeps no current quantity or balance of its own (all zero).
Future<void> buildBoxLedgerDb(String path) => _run(path, [
      'CREATE TABLE Boxes (box_id INTEGER PRIMARY KEY AUTOINCREMENT, old_box_id INTEGER, box_main_acc INTEGER, '
          'box_main_acc_name TEXT, box_name TEXT, box_money_no INTEGER, is_cash_box_or_bank INTEGER, sumacc INTEGER)',
      "INSERT INTO Boxes VALUES (1,0,1,'الاصول','العملاء',0,0,4), (2,0,2,'الخصوم','الموردين',0,0,2), "
          "(3,0,5,'المصاريف','المصاريف',0,0,0), (4,0,5,'المصاريف','الموظفين',0,0,1), (5,0,4,'ايرادات','المبيعات',0,4,2), "
          "(6,0,3,'التكاليف','المشتريات',0,3,1), (7,0,1,'الاصول','الاصول',0,0,0), (8,0,1,'الاصول','الصناديق والبنوك',0,99,4)",
      'CREATE TABLE Accounts (acc_id INTEGER PRIMARY KEY AUTOINCREMENT, old_acc_id INTEGER, acc_fireid TEXT, main_box_id INTEGER, '
          'Acc_name TEXT, details TEXT, type INTEGER, money_type INTEGER, phone TEXT, openbal REAL, money_no INTEGER, '
          'on_him REAL, for_him REAL, current_bal REAL, mobile TEXT, salary REAL, lastmoneyno INTEGER, sms INTEGER)',
      // System accounts (sales, purchases, salaries), cash and banks, customers, suppliers.
      "INSERT INTO Accounts VALUES "
          "(1,0,'fA1',8,'الصندوق','',0,0,NULL,0,0,1,0,0,'',0,0,0), (2,0,'fA2',8,'البنك','',0,0,NULL,0,0,1,0,0,'',0,0,0), "
          "(5,0,'fA5',5,'مبيعات اجل','',0,0,NULL,0,0,1,0,0,'',0,1,0), (7,0,'fA7',5,'مبيعات نقدا','',0,0,NULL,0,0,1,0,0,'',0,2,0), "
          "(11,0,'fA11',6,'مشتريات نقدا','',0,0,NULL,0,0,1,0,0,'',0,0,0), (12,0,'fA12',4,'ملخص رواتب الموظفين','',0,0,NULL,0,0,1,0,0,'',0,0,0), "
          "(19,0,'fA19',8,'حساب محفظة','',0,0,NULL,7765,0,1,0,0,'',0,0,1), (20,0,'fA20',8,'محفظة رقمية','',0,0,NULL,30,0,1,0,0,'',0,0,0), "
          "(79,0,'fA79',1,'عميل الاختبار الأول','',0,0,NULL,0,0,1,0,0,'',0,0,0), "
          "(80,0,'fA80',1,'عميل الاختبار الثاني','',0,0,NULL,250,0,1,0,0,'770000111',0,0,0), "
          "(81,0,'fA81',1,'عميل بلا حركة','',0,0,NULL,0,0,1,0,0,'',0,0,0), "
          "(84,0,'fA84',2,'مورد الاختبار','',0,0,NULL,50000,0,0,1,0,'788889999',0,0,0), "
          "(85,0,'fA85',2,'مورد بقيد افتتاحي','',0,0,NULL,900,0,1,0,0,'',0,0,0)",
      'CREATE TABLE Acc_op (id INTEGER PRIMARY KEY AUTOINCREMENT, main_id INTEGER, acc_id INTEGER, main_box_id INTEGER, '
          'for_him REAL, on_him REAL, op_sum REAL, money_no INTEGER, op_type_no INTEGER, op_type_name TEXT, stropdate TEXT, draft TEXT)',
      // Cash purchases (cash credited), cash sales (cash debited), a payment
      // voucher to a customer, a supplier's opening balance entered in the
      // journal (and also in Accounts.openbal: counted once).
      "INSERT INTO Acc_op VALUES "
          "(199,1,11,6,0,3000,3000,1,15,'ف شراء نقدا','25/01/2026',''), (200,1,1,8,3000,0,3000,1,15,'ف شراء نقدا','25/01/2026',''), "
          "(207,1,7,5,31000,0,31000,1,11,'ف بيع نقدا','07/02/2026',''), (208,1,1,8,0,31000,31000,1,11,'ف بيع نقدا','07/02/2026',''), "
          "(211,1,79,1,0,12000,12000,1,31,'سنـد صــرف','07/02/2026',''), (212,1,1,8,12000,0,12000,1,31,'سنـد صــرف','07/02/2026',''), "
          "(215,0,85,2,900,0,900,1,-1,'لـــه','28/11/2026','رصيد افتتاحي')",
      'CREATE TABLE items (item_id INTEGER PRIMARY KEY AUTOINCREMENT, barcode INTEGER, name TEXT, itemclass TEXT, price REAL, '
          'price2 REAL, cost REAL, open_bal REAL, current_bal REAL, unit_no INTEGER, money_no INTEGER, unit_name TEXT, '
          'store_no INTEGER, store_name TEXT, img_src TEXT, op_date INTEGER, lastsal INTEGER, exep_date TEXT, updateddate INTEGER)',
      "INSERT INTO items VALUES "
          "(1,1,'خاتم أزرق','خواتم',3000,0,1200,0,0,0,0,'حبه',1,'المخزن الرئيسي',NULL,0,20260207,'',0), "
          "(2,2,'خاتم فضة','تصنيف عام',3000,0,900,4,0,0,0,'حبه',1,'المخزن الرئيسي',NULL,0,20260207,'',0), "
          "(3,971375214029,'قلادة فضة','تصنيف عام',3100,0,900,0,0,0,0,'حبه',1,'المخزن الرئيسي',NULL,0,20260207,'',0)",
      'CREATE TABLE subitems (id INTEGER PRIMARY KEY AUTOINCREMENT, main_item_id INTEGER, barcode TEXT, name TEXT, '
          'price REAL, price2 REAL, cost REAL, unit_no INTEGER, unit_name TEXT, unit_qty REAL, unitqty REAL, store_no INTEGER)',
      "INSERT INTO subitems VALUES (1,1,'1','خاتم أزرق',3000,0,1200,0,'حبه',NULL,1,1), "
          "(2,1,'0','خاتم أزرق',15000,0,6000,0,'علبة',NULL,5,0), (3,2,'2','خاتم فضة',3000,0,900,0,'حبه',NULL,1,1)",
      'CREATE TABLE inv_inf (id INTEGER PRIMARY KEY AUTOINCREMENT, private_id INTEGER, inv_type INTEGER, op_type_name TEXT, '
          'inv_type_sal INTEGER, inv_type_buy INTEGER, strinvdate TEXT, inv_total REAL, acc_no INTEGER, acc_name TEXT)',
      "INSERT INTO inv_inf VALUES (1,1,15,'ف شراء نقدا',0,1,'25/01/2026',3000,0,''), (2,2,11,'ف بيع نقدا',1,0,'07/02/2026',31000,79,'عميل الاختبار الأول'), "
          "(3,3,15,'ف شراء نقدا',0,1,'07/02/2026',0,0,'')",
      'CREATE TABLE inv_infdt (id INTEGER PRIMARY KEY AUTOINCREMENT, private_id INTEGER, inv_type INTEGER, inv_type_sal INTEGER, '
          'inv_type_buy INTEGER, item_id INTEGER, item_barcode TEXT, item_name TEXT, unit_name TEXT, unit_qty REAL, '
          'item_cost REAL, item_price REAL, qty REAL, acc_no INTEGER, stor_no INTEGER)',
      // Item 1: bought 10 pieces + 2 boxes of 5, sold 3 → 17. Item 2: opening
      // 4, bought 6, sold 1 → 9. Item 3: bought 1, sold 1 → 0.
      "INSERT INTO inv_infdt VALUES "
          "(1,1,15,0,1,1,'1','خاتم أزرق','حبه',1,1200,3000,10,0,1), (2,3,15,0,1,1,'1','خاتم أزرق','علبة',5,6000,15000,2,0,1), "
          "(3,2,11,1,0,1,'1','خاتم أزرق','حبه',1,1200,3000,3,79,1), (4,1,15,0,1,2,'2','خاتم فضة','حبه',1,900,3000,6,0,1), "
          "(5,2,11,1,0,2,'2','خاتم فضة','حبه',1,900,3000,1,79,1), (6,1,15,0,1,3,'971375214029','قلادة فضة','حبه',1,900,3100,1,0,1), "
          "(7,2,11,1,0,3,'971375214029','قلادة فضة','حبه',1,900,3100,1,79,1)",
      // Priced offers: never quantities (empty here, as in the app's files).
      'CREATE TABLE priceaff_infdt (id INTEGER PRIMARY KEY, item_id INTEGER, inv_type_sal INTEGER, inv_type_buy INTEGER, qty REAL, item_price REAL)',
      'CREATE TABLE money_types (id INTEGER PRIMARY KEY AUTOINCREMENT, money_name TEXT, money_draft TEXT, short_draft TEXT, '
          'money_exching REAL, islocalmoney INTEGER)',
      "INSERT INTO money_types VALUES (1,'عملــه محليه','ر.ي','ريال',1,1), (2,'ريال سعودي','ر.س','ريال سعودي',1,0), (3,'دولار','\$','دولار',1,0)",
      'CREATE TABLE stors (id INTEGER PRIMARY KEY AUTOINCREMENT, stor_fireid TEXT, stor_name TEXT)',
      "INSERT INTO stors VALUES (1,'s1','المخزن الرئيسي')",
      'CREATE TABLE tempserverAccounts (acc_id INTEGER, acc_fireid TEXT, Acc_name TEXT, main_box_id INTEGER)',
      'CREATE TABLE tempitems (id INTEGER, name TEXT, price REAL, cost REAL)',
      'CREATE TABLE users_server (id INTEGER PRIMARY KEY, users_no INTEGER, users_name TEXT, password TEXT)',
      "INSERT INTO users_server VALUES (1,1,'المدير','x'), (2,2,'محمد','y')",
    ]);

/// The same kind of database in English with a TREE of accounts (each
/// account under a parent: «Accounts Receivable», «Accounts Payable»,
/// «Cash and Bank») and a journal of debit / credit lines.
Future<void> buildTreeLedgerDb(String path) => _run(path, [
      'CREATE TABLE gl_accounts (AccountID INTEGER PRIMARY KEY, ParentID INTEGER, AccountName TEXT, Mobile TEXT, OpeningBalance REAL)',
      "INSERT INTO gl_accounts VALUES (1,0,'Assets',NULL,0), (2,1,'Accounts Receivable',NULL,0), (3,1,'Cash and Bank',NULL,0), "
          "(4,0,'Liabilities',NULL,0), (5,4,'Accounts Payable',NULL,0), (6,0,'Revenue',NULL,0), "
          "(10,2,'Acme Trading',  '+966500000001', 1000), (11,2,'Blue Sky LLC', NULL, 0), "
          "(20,5,'Steel Works Co', '+966500000002', 0), (30,3,'Main Cash', NULL, 500), (31,3,'Al Rajhi Bank', NULL, 0), "
          "(40,6,'Sales', NULL, 0)",
      'CREATE TABLE journal_lines (LineID INTEGER PRIMARY KEY, EntryDate TEXT, AccountID INTEGER, Debit REAL, Credit REAL, Memo TEXT, IsVoided INTEGER)',
      "INSERT INTO journal_lines VALUES "
          "(1,'2026-10-01',10,2500,0,'Invoice 1',0), (2,'2026-10-01',40,0,2500,'Invoice 1',0), "
          "(3,'2026-10-05',31,1500,0,'Receipt',0), (4,'2026-10-05',10,0,1500,'Receipt',0), "
          "(5,'2026-10-07',20,0,7000,'Bill 9',0), (6,'2026-10-08',30,0,300,'Petty',0), "
          "(7,'2026-10-09',10,999,0,'Voided',1)",
    ]);
