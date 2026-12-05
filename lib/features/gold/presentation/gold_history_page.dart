import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart' as intl;

import '../domain/gold_models.dart';
import 'gold_providers.dart';
import 'gold_theme.dart';

/// Every purchase and sale, newest first. Deleting is allowed only while the
/// wallet stays valid (a purchase a later sale needs cannot be removed).
class GoldHistoryPage extends ConsumerWidget {
  const GoldHistoryPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final p = ref.watch(goldPortfolioProvider);
    return Scaffold(
      backgroundColor: GoldTheme.page(context),
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        foregroundColor: GoldTheme.text(context),
        centerTitle: true,
        title: Text(gt(context, 'السجل', 'History'), style: GoldTheme.style(context, size: 17, weight: FontWeight.w800)),
      ),
      body: p.when(
        loading: () => const Center(child: CircularProgressIndicator(color: GoldTheme.gold)),
        error: (_, _) => const SizedBox.shrink(),
        data: (portfolio) {
          final list = portfolio.entries.reversed.toList();
          if (list.isEmpty) {
            return Center(
              child: Text(gt(context, 'ما فيه عمليات بعد', 'No records yet'),
                  style: GoldTheme.style(context, color: GoldTheme.muted(context))),
            );
          }
          return ListView.separated(
            padding: const EdgeInsets.all(16),
            itemCount: list.length,
            separatorBuilder: (_, _) => const SizedBox(height: 8),
            itemBuilder: (c, i) => _Row(list[i]),
          );
        },
      ),
    );
  }
}

class _Row extends ConsumerWidget {
  const _Row(this.e);
  final GoldEntry e;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final buy = e.kind == GoldEntryKind.buy;
    return GoldCard(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      child: Row(children: [
        CircleAvatar(
          radius: 18,
          backgroundColor: (buy ? GoldTheme.up : GoldTheme.down).withValues(alpha: .15),
          child: Icon(buy ? Icons.south_west_rounded : Icons.north_east_rounded,
              size: 18, color: buy ? GoldTheme.up : GoldTheme.down),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('${buy ? gt(context, 'شراء', 'Buy') : gt(context, 'بيع', 'Sell')} · ${goldGrams(e.grams)} · ${e.karat.value}K',
                style: GoldTheme.style(context, weight: FontWeight.w800)),
            Text(
              [
                '${goldMoney(e.pricePerGram, e.currency, digits: 2)}/g',
                if (e.makingPerGram > 0) gt(context, 'مصنعية ${goldMoney(e.makingPerGram, e.currency, digits: 2)}/g',
                    'making ${goldMoney(e.makingPerGram, e.currency, digits: 2)}/g'),
                intl.DateFormat('yyyy/MM/dd').format(e.at.toLocal()),
              ].join(' · '),
              style: GoldTheme.style(context, size: 11.5, weight: FontWeight.w500, color: GoldTheme.muted(context)),
            ),
          ]),
        ),
        IconButton(
          icon: Icon(Icons.delete_outline_rounded, color: GoldTheme.muted(context)),
          onPressed: () async {
            final ok = await showDialog<bool>(
              context: context,
              builder: (c) => AlertDialog(
                backgroundColor: GoldTheme.surface(c),
                content: Text(gt(c, 'حذف هذه العملية؟', 'Delete this record?'), style: GoldTheme.style(c)),
                actions: [
                  TextButton(onPressed: () => Navigator.pop(c, false), child: Text(gt(c, 'إلغاء', 'Cancel'))),
                  TextButton(onPressed: () => Navigator.pop(c, true), child: Text(gt(c, 'حذف', 'Delete'))),
                ],
              ),
            );
            if (ok != true) return;
            try {
              final store = await ref.read(goldStoreProvider.future);
              await store.remove(e.id);
              ref.read(goldRevisionProvider.notifier).state++;
            } on GoldRuleError {
              if (context.mounted) {
                ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                  content: Text(gt(context, 'ما ينفع: عملية بيع لاحقة تعتمد على هذا الشراء.',
                      'Not possible: a later sale relies on this purchase.')),
                ));
              }
            }
          },
        ),
      ]),
    );
  }
}
