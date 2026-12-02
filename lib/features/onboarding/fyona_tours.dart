import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../core/theme/app_colors.dart';
import '../../core/tour/fyona_tour.dart';
import '../inventory/presentation/widgets/falcon_ambient.dart';

/// The first-time explainers (owner, 02-12), in plain spoken Arabic.
/// Anchors: `biz.sara`, `personal.sara`, `personal.merchants`, `inv.falcon`,
/// `drawer.branches`.
abstract final class FyonaTours {
  static bool _ar(BuildContext c) => Localizations.localeOf(c).languageCode == 'ar';

  /// Business, first visit: Sara, then the long press. «تخطي» on Sara still
  /// shows the long-press explainer.
  static Future<void> business(BuildContext context) async {
    final ar = _ar(context);
    await FyonaTour.maybeRun(context, 'business_v1', [
      _sara(ar, 'biz.sara', business: true, skipTo: 1),
      _longPress(ar),
    ]);
    if (context.mounted) await FyonaTour.markDone('long_press_v1');
  }

  /// Personal, first visit: Sara, my accounts with merchants, the long press
  /// (only if Business did not show it already).
  static Future<void> personal(BuildContext context) async {
    final ar = _ar(context);
    final longPressSeen = await FyonaTour.isDone('long_press_v1');
    if (!context.mounted) return;
    await FyonaTour.maybeRun(context, 'personal_v1', [
      _sara(ar, 'personal.sara', business: false, skipTo: 1),
      TourStep(
        anchor: 'personal.merchants',
        art: (loop) => _MerchantsArt(loop),
        skipTo: longPressSeen ? null : 2,
        title: ar ? 'حساباتي مع التجار' : 'My accounts with merchants',
        points: ar
            ? const [
                'إذا تتعامل مع تاجر وتتدين منه، اربط حسابك معه من هنا',
                'تشوف كل ديونك عنده مباشرة، أول بأول',
                'كل فاتورة وكل دفعة تنزل عندك بالتفصيل',
                'ما تحتاج تسأل التاجر كم عليك، كل شي قدامك',
              ]
            : const [
                'Buy on credit from a merchant? Link your account with them here',
                'See everything you owe them, live',
                'Every invoice and payment shows up in detail',
                'No need to ask how much you owe: it is all in front of you',
              ],
      ),
      if (!longPressSeen) _longPress(ar),
    ]);
    if (context.mounted) await FyonaTour.markDone('long_press_v1');
  }

  /// Inventory, first visit with the Falcon on screen.
  static Future<void> inventory(BuildContext context) {
    final ar = _ar(context);
    return FyonaTour.maybeRun(context, 'inventory_falcon_v1', requireAnchor: 'inv.falcon', [
      TourStep(
        anchor: 'inv.falcon',
        art: (loop) => _FalconArt(loop),
        title: ar ? 'هذا الصقر، محلّل بضاعتك' : 'This is Falcon, your stock analyst',
        points: ar
            ? const [
                'يراجع مخزونك كله ويقول لك ايش ماشي وايش واقف',
                'ينبّهك على الأصناف اللي قربت تخلص قبل لا تنقطع',
                'يقترح عليك ايش تطلب وايش تخفّض عشان ما تخسر',
                'اضغط عليه مرة ويبدأ، أو اضغط مطوّل وتشوف شرحه',
              ]
            : const [
                'Reviews all your stock: what sells and what sits',
                'Warns you about items running out before they do',
                'Suggests what to reorder and what to discount',
                'Tap it to start, or hold it to read what it does',
              ],
      ),
    ]);
  }

  /// The side menu, first time it opens in Business.
  static Future<void> branches(BuildContext context) {
    final ar = _ar(context);
    return FyonaTour.maybeRun(context, 'branches_v1',
        delay: const Duration(milliseconds: 650), requireAnchor: 'drawer.branches', [
      TourStep(
        anchor: 'drawer.branches',
        art: (loop) => _BranchesArt(loop),
        title: ar ? 'إدارة الفروع' : 'Branch management',
        points: ar
            ? const [
                'كل فرع له حساباته ومخزونه وموظفينه لحاله',
                'تتنقّل بين فروعك من هنا بضغطة وحدة',
                'تضيف فرع جديد وتحدد مين يشتغل فيه',
                'وتقدر تشوف كل الفروع مع بعض في مكان واحد',
              ]
            : const [
                'Each branch keeps its own accounts, stock and staff',
                'Switch between branches from here in one tap',
                'Add a new branch and choose who works in it',
                'And see all branches together in one place',
              ],
      ),
    ]);
  }

  static TourStep _sara(bool ar, String anchor, {required bool business, int? skipTo}) => TourStep(
        anchor: anchor,
        skipTo: skipTo,
        art: (loop) => _SaraArt(loop, ar: ar),
        title: ar ? 'هذي سارة، تنفّذ لك مو بس ترد' : 'Meet Sara: she does, not just answers',
        points: ar
            ? business
                ? const [
                    'سارة مو بس للأسئلة، أي طلب تطلبه منها تنفّذه',
                    'اطلب أي تقرير عن شغلك وتجيبه لك جاهز وصحيح',
                    'قل لها افتحي المبيعات أو المخزون وتفتحه لك على طول',
                    'تعطيك نصايح واستشارات تساعدك تكبّر شغلك',
                    'اضغط على زر الرسالة واكتب أو تكلّم بطلبك',
                  ]
                : const [
                    'اسألها عن مصاريفك ودخلك وتعطيك الجواب على طول',
                    'قل لها سجّلي مصروف أو افتحي الميزانية وتنفّذ لك',
                    'تعطيك نصايح ترتّب فيها فلوسك وتوفّر أكثر',
                    'اضغط على زر الرسالة واكتب أو تكلّم بطلبك',
                  ]
            : business
                ? const [
                    'Sara is not just for questions: she carries out your requests',
                    'Ask for any report on your business and get it ready and correct',
                    'Tell her to open sales or stock and she opens it right away',
                    'She gives advice to help your business grow',
                    'Tap the message button and type or speak your request',
                  ]
                : const [
                    'Ask about your spending and income and get the answer at once',
                    'Tell her to record an expense or open the budget and she does it',
                    'She gives tips to organise your money and save more',
                    'Tap the message button and type or speak your request',
                  ],
      );

  static TourStep _longPress(bool ar) => TourStep(
        art: (loop) => _LongPressArt(loop, ar: ar),
        title: ar ? 'اضغط مطوّل وتفهم أي زر' : 'Hold any button to learn it',
        points: ar
            ? const [
                'أي زر ما تعرف ايش يسوي؟ اضغط عليه ضغطة مطوّلة',
                'يطلع لك شرح بسيط: ايش فكرته وكيف تستخدمه',
                'الضغطة العادية تشغّل الزر مثل ما هو، ما يتغيّر شي',
                'جرّبها على أي زر في التطبيق',
              ]
            : const [
                'Not sure what a button does? Press and hold it',
                'A short card explains its idea and how to use it',
                'A normal tap still works exactly as before',
                'Try it on any button in the app',
              ],
      );
}

// ── Drawings ────────────────────────────────────────────────────────────────

class _SaraArt extends StatelessWidget {
  const _SaraArt(this.loop, {required this.ar});
  final Animation<double> loop;
  final bool ar;

  @override
  Widget build(BuildContext context) {
    final chips = ar ? const ['تقرير', 'افتح شاشة', 'نصيحة', 'نفّذ'] : const ['Report', 'Open', 'Advice', 'Do it'];
    const spots = [Offset(-92, -30), Offset(78, -38), Offset(-84, 34), Offset(86, 30)];
    return AnimatedBuilder(
      animation: loop,
      builder: (_, _) {
        final t = loop.value;
        final b = TourArtKit.breath(t);
        return SizedBox(
          width: 260,
          height: 118,
          child: Stack(alignment: Alignment.center, clipBehavior: Clip.none, children: [
            Container(
              width: 84 + 14 * b,
              height: 84 + 14 * b,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: AppColors.primary.withValues(alpha: .10 + .10 * b),
              ),
            ),
            Container(
              width: 72,
              height: 72,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                border: Border.all(color: AppColors.primary, width: 2.5),
              ),
              child: ClipOval(child: Image.asset('assets/images/sara_avatar.jpg', fit: BoxFit.cover)),
            ),
            for (var i = 0; i < chips.length; i++)
              Transform.translate(
                offset: spots[i] * (.85 + .15 * _wave(t, i)),
                child: TourArtKit.bubble(chips[i], opacity: _wave(t, i)),
              ),
          ]),
        );
      },
    );
  }

  /// Each chip fades in, holds, fades out, one after the other.
  static double _wave(double t, int i) {
    final x = (t - i * .18) % 1;
    if (x < .15) return x / .15;
    if (x < .6) return 1;
    if (x < .8) return 1 - (x - .6) / .2;
    return 0;
  }
}

class _LongPressArt extends StatelessWidget {
  const _LongPressArt(this.loop, {required this.ar});
  final Animation<double> loop;
  final bool ar;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: loop,
      builder: (_, _) {
        final t = loop.value;
        final down = Curves.easeInOutCubic.transform((t / .22).clamp(0, 1));
        final hold = ((t - .22) / .4).clamp(0.0, 1.0);
        final card = Curves.easeOutBack.transform(((t - .62) / .18).clamp(0, 1));
        final fade = t > .9 ? 1 - (t - .9) / .1 : 1.0;
        return Opacity(
          opacity: fade.clamp(0, 1),
          child: SizedBox(
            width: 240,
            height: 118,
            child: Stack(alignment: Alignment.center, clipBehavior: Clip.none, children: [
              Positioned(
                top: 0,
                child: Transform.scale(
                  scale: card,
                  child: Opacity(
                    opacity: card.clamp(0, 1),
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                      decoration: BoxDecoration(
                        color: const Color(0xFF0C0C0E),
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: AppColors.primary, width: 1.5),
                      ),
                      child: Row(mainAxisSize: MainAxisSize.min, children: [
                        const Icon(Icons.info_outline_rounded, size: 15, color: Colors.white),
                        const SizedBox(width: 6),
                        Text(ar ? 'هذا الزر يسجّل البيع' : 'This button records a sale',
                            style: const TextStyle(fontFamily: 'Cairo', fontSize: 11, color: Colors.white, fontWeight: FontWeight.w700)),
                      ]),
                    ),
                  ),
                ),
              ),
              Positioned(
                top: 50,
                child: Stack(alignment: Alignment.center, children: [
                  SizedBox(
                    width: 112,
                    height: 44,
                    child: CustomPaint(painter: _HoldRingPainter(hold)),
                  ),
                  Container(
                    width: 100,
                    height: 34,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: AppColors.primary.withValues(alpha: .12 + .15 * hold),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Text(ar ? 'بيع' : 'Sell',
                        style: const TextStyle(fontFamily: 'Cairo', fontWeight: FontWeight.w800, color: AppColors.primary)),
                  ),
                ]),
              ),
              Positioned(
                top: 58 + 34 * (1 - down),
                left: 128,
                child: Opacity(
                  opacity: down,
                  child: Transform.scale(
                    scale: 1 - .08 * (hold > 0 && hold < 1 ? 1 : 0),
                    child: Icon(Icons.touch_app_rounded, size: 40, color: Theme.of(context).brightness == Brightness.dark ? Colors.white : const Color(0xFF16181D)),
                  ),
                ),
              ),
            ]),
          ),
        );
      },
    );
  }
}

class _HoldRingPainter extends CustomPainter {
  _HoldRingPainter(this.p);
  final double p;
  @override
  void paint(Canvas canvas, Size size) {
    if (p <= 0) return;
    final r = RRect.fromRectAndRadius(Offset.zero & size, const Radius.circular(16));
    final path = Path()..addRRect(r);
    final metric = path.computeMetrics().first;
    canvas.drawPath(
      metric.extractPath(0, metric.length * p),
      Paint()
        ..color = AppColors.primary
        ..style = PaintingStyle.stroke
        ..strokeWidth = 3
        ..strokeCap = StrokeCap.round,
    );
  }

  @override
  bool shouldRepaint(_HoldRingPainter o) => o.p != p;
}

class _FalconArt extends StatelessWidget {
  const _FalconArt(this.loop);
  final Animation<double> loop;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: loop,
      builder: (_, _) {
        final t = loop.value;
        final bob = math.sin(2 * math.pi * t) * 5;
        return SizedBox(
          width: 240,
          height: 118,
          child: Stack(alignment: Alignment.center, children: [
            for (var k = 0; k < 2; k++)
              Builder(builder: (_) {
                final r = (t + k * .5) % 1;
                return Container(
                  width: 50 + 90 * r,
                  height: 50 + 90 * r,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    border: Border.all(color: AppColors.primary.withValues(alpha: (1 - r) * .5), width: 2),
                  ),
                );
              }),
            Transform.translate(offset: Offset(0, bob), child: const FalconMark(58)),
            Positioned(
              bottom: 4,
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                for (var i = 0; i < 5; i++)
                  Container(
                    margin: const EdgeInsets.symmetric(horizontal: 3),
                    width: 9,
                    height: 6 + 16 * TourArtKit.breath((t + i * .13) % 1),
                    decoration: BoxDecoration(
                      color: i == 3 ? AppColors.danger : AppColors.success,
                      borderRadius: BorderRadius.circular(3),
                    ),
                  ),
              ]),
            ),
          ]),
        );
      },
    );
  }
}

class _BranchesArt extends StatelessWidget {
  const _BranchesArt(this.loop);
  final Animation<double> loop;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: loop,
      builder: (_, _) => SizedBox(
        width: 240,
        height: 118,
        child: CustomPaint(painter: _BranchesPainter(loop.value), child: const SizedBox.expand()),
      ),
    );
  }
}

class _BranchesPainter extends CustomPainter {
  _BranchesPainter(this.t);
  final double t;
  @override
  void paint(Canvas canvas, Size size) {
    final hub = Offset(size.width / 2, size.height * .32);
    final nodes = [
      Offset(size.width * .18, size.height * .82),
      Offset(size.width * .5, size.height * .86),
      Offset(size.width * .82, size.height * .82),
    ];
    final active = (t * 3).floor() % 3;
    for (var i = 0; i < nodes.length; i++) {
      final grow = Curves.easeInOutCubic.transform(((t * 3 - i * .2) % 1).clamp(0, 1));
      final line = Paint()
        ..color = (i == active ? AppColors.primary : AppColors.primary.withValues(alpha: .35))
        ..strokeWidth = i == active ? 3 : 2
        ..strokeCap = StrokeCap.round;
      canvas.drawLine(hub, Offset.lerp(hub, nodes[i], i == active ? grow : 1)!, line);
      canvas.drawCircle(nodes[i], i == active ? 15 : 12,
          Paint()..color = i == active ? AppColors.primary : AppColors.primary.withValues(alpha: .25));
      _icon(canvas, Icons.storefront_rounded, nodes[i], 15, i == active ? Colors.white : AppColors.primary);
    }
    canvas.drawCircle(hub, 21, Paint()..color = AppColors.primary);
    _icon(canvas, Icons.account_tree_rounded, hub, 21, Colors.white);
  }

  void _icon(Canvas canvas, IconData icon, Offset c, double size, Color color) {
    final tp = TextPainter(
      text: TextSpan(
        text: String.fromCharCode(icon.codePoint),
        style: TextStyle(fontFamily: icon.fontFamily, package: icon.fontPackage, fontSize: size, color: color),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    tp.paint(canvas, c - Offset(tp.width / 2, tp.height / 2));
  }

  @override
  bool shouldRepaint(_BranchesPainter o) => o.t != t;
}

class _MerchantsArt extends StatelessWidget {
  const _MerchantsArt(this.loop);
  final Animation<double> loop;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: loop,
      builder: (_, _) {
        final t = loop.value;
        final link = Curves.easeInOutCubic.transform((t / .35).clamp(0, 1));
        final travel = Curves.easeInOutSine.transform(((t - .35) / .45).clamp(0, 1));
        final badge = Curves.easeOutBack.transform(((t - .2) / .2).clamp(0, 1));
        return SizedBox(
          width: 240,
          height: 118,
          child: Stack(clipBehavior: Clip.none, children: [
            Positioned(
              left: 34,
              right: 34,
              top: 56,
              child: Align(
                alignment: AlignmentDirectional.centerStart,
                child: FractionallySizedBox(
                  widthFactor: link,
                  child: Container(height: 3, decoration: BoxDecoration(
                    color: AppColors.primary, borderRadius: BorderRadius.circular(2))),
                ),
              ),
            ),
            const Positioned(left: 8, top: 36, child: _Node(Icons.person_rounded)),
            const Positioned(right: 8, top: 36, child: _Node(Icons.storefront_rounded)),
            if (t > .35 && t < .85)
              Positioned(
                // The invoice travels from the merchant to you.
                left: 190 - 150 * travel,
                top: 36,
                child: const Icon(Icons.receipt_long_rounded, size: 26, color: AppColors.gold),
              ),
            Positioned(
              left: 0,
              right: 0,
              top: 4,
              child: Center(
                child: Transform.scale(
                  scale: badge,
                  child: TourArtKit.bubble(
                      Localizations.localeOf(context).languageCode == 'ar' ? 'مرتبط' : 'Linked'),
                ),
              ),
            ),
          ]),
        );
      },
    );
  }
}

class _Node extends StatelessWidget {
  const _Node(this.icon);
  final IconData icon;
  @override
  Widget build(BuildContext context) => Container(
        width: 44,
        height: 44,
        decoration: BoxDecoration(
          color: AppColors.primary.withValues(alpha: .14),
          shape: BoxShape.circle,
          border: Border.all(color: AppColors.primary, width: 2),
        ),
        child: Icon(icon, color: AppColors.primary, size: 24),
      );
}
