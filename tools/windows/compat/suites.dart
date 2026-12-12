// The app's own tests, to run inside the built Windows program (see README).
import '../../../test/business_local_ledger_test.dart' as t0;
import '../../../test/business_commerce_sales_test.dart' as t1;
import '../../../test/business_lot_tracking_test.dart' as t2;
import '../../../test/business_inventory_reconciliation_test.dart' as t3;
import '../../../test/business_inventory_report_test.dart' as t4;
import '../../../test/business_branch_transfer_test.dart' as t5;
import '../../../test/consistency_audit_edit_test.dart' as t6;
import '../../../test/consistency_audit_negative_test.dart' as t7;
import '../../../test/consistency_audit_parties_test.dart' as t8;
import '../../../test/business_sync_engine_test.dart' as t9;
import '../../../test/business_sync_convergence_test.dart' as t10;
import '../../../test/business_sync_reapproval_test.dart' as t11;
import '../../../test/consistency_audit_sync_test.dart' as t12;
import '../../../test/import/import_sync_test.dart' as t13;
import '../../../test/backup/backup_engine_test.dart' as t14;
import '../../../test/backup/backup_coordinator_test.dart' as t15;
import '../../../test/backup/backup_service_test.dart' as t16;
import '../../../test/backup/backup_personal_test.dart' as t17;
import '../../../test/backup/backup_real_ledger_test.dart' as t18;
import '../../../test/backup/business_file_restore_test.dart' as t19;
import '../../../test/backup/business_merge_test.dart' as t20;
import '../../../test/backup/business_reset_restore_test.dart' as t21;
import '../../../test/backup/business_restore_merge_test.dart' as t22;
import '../../../test/media/media_layer_test.dart' as t23;
import '../../../test/media/chat_cloud_media_test.dart' as t24;
import '../../../test/export/accounting_export_test.dart' as t25;
import '../../../test/printing/windows_spooler_test.dart' as t26;
import '../../../test/printing/print_engine_test.dart' as t27;
import '../../../test/printing/ipp_real_printer_test.dart' as t28;
import '../../../test/printing/ipp_tls_upgrade_test.dart' as t29;
import '../../../test/desktop/desk_gs1_test.dart' as t30;

final suites = <String, Map<String, void Function()>>{
  'ledger': {
    'business_local_ledger': t0.main,
    'business_commerce_sales': t1.main,
    'business_lot_tracking': t2.main,
    'business_inventory_reconciliation': t3.main,
    'business_inventory_report': t4.main,
    'business_branch_transfer': t5.main,
    'consistency_audit_edit': t6.main,
    'consistency_audit_negative': t7.main,
    'consistency_audit_parties': t8.main,
  },
  'sync': {
    'business_sync_engine': t9.main,
    'business_sync_convergence': t10.main,
    'business_sync_reapproval': t11.main,
    'consistency_audit_sync': t12.main,
    'import/import_sync': t13.main,
  },
  'backup': {
    'backup/backup_engine': t14.main,
    'backup/backup_coordinator': t15.main,
    'backup/backup_service': t16.main,
    'backup/backup_personal': t17.main,
    'backup/backup_real_ledger': t18.main,
    'backup/business_file_restore': t19.main,
    'backup/business_merge': t20.main,
    'backup/business_reset_restore': t21.main,
    'backup/business_restore_merge': t22.main,
    'media/media_layer': t23.main,
    'media/chat_cloud_media': t24.main,
    'export/accounting_export': t25.main,
  },
  'printing': {
    'printing/windows_spooler': t26.main,
    'printing/print_engine': t27.main,
    'printing/ipp_real_printer': t28.main,
    'printing/ipp_tls_upgrade': t29.main,
  },
  'desk': {
    'desktop/desk_gs1': t30.main,
  },
};
