import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../core/theme/app_colors.dart';
import '../../core/tour/fyona_tour.dart';
import '../../shared/widgets/premium_switch_transition.dart';

/// The first-time explainers (owner, 02-12), in plain spoken Arabic: short
/// points, a small moving icon, the card right on the explained button.
/// Anchors: `biz.sara`, `personal.sara`, `personal.merchants`, `inv.falcon`,
/// `drawer.branches`.
abstract final class FyonaTours {
  static bool _ar(BuildContext c) => Localizations.localeOf(c).languageCode == 'ar';

  /// A section switch covers the screen: tours wait for it to open.
  static void _watchSwitch() => FyonaTour.busy = () => PremiumSwitch.current.value != null;

  /// Business, first visit: Sara, then the long press. «تخطي» on Sara still
  /// shows the long-press explainer.
  static Future<void> business(BuildContext context) async {
    _watchSwitch();
    final ar = _ar(context);
    final played = await FyonaTour.maybeRun(context, 'business_v2', [
      _sara(ar, 'biz.sara', business: true, skipTo: 1),
      _longPress(ar),
    ]);
    if (played) await FyonaTour.markDone('long_press_v1');
  }

  /// Personal, first visit: Sara, my accounts with merchants, the long press
  /// (only if Business did not show it already).
  static Future<void> personal(BuildContext context) async {
    _watchSwitch();
    final ar = _ar(context);
    final longPressSeen = await FyonaTour.isDone('long_press_v1');
    if (!context.mounted) return;
    final played = await FyonaTour.maybeRun(context, 'personal_v2', [
      _sara(ar, 'personal.sara', business: false),
      TourStep(
        anchor: 'personal.merchants',
        art: (loop) => _Badge(loop, child: const Icon(Icons.storefront_rounded, color: Colors.white, size: 24)),
        title: ar ? 'حساباتي مع التجار' : 'My accounts with merchants',
        points: ar
            ? const [
                'تتدين من تاجر؟ اربط حسابك معه من هنا',
                'تشوف كم عليك عنده أول بأول',
                'كل فاتورة ودفعة توصلك بالتفصيل',
              ]
            : const [
                'Buy on credit? Link your account with the merchant here',
                'See what you owe them, live',
                'Every invoice and payment, in detail',
              ],
      ),
      if (!longPressSeen) _longPress(ar),
    ]);
    if (played) await FyonaTour.markDone('long_press_v1');
  }

  /// Inventory, first visit with the Falcon on screen.
  static Future<void> inventory(BuildContext context) {
    _watchSwitch();
    final ar = _ar(context);
    return FyonaTour.maybeRun(context, 'inventory_falcon_v2', requireAnchor: 'inv.falcon', [
      TourStep(
        anchor: 'inv.falcon',
        art: (loop) => _FalconBadge(loop),
        title: ar ? 'الصقر، محلّل بضاعتك' : 'The Falcon, your stock analyst',
        points: ar
            ? const [
                'يقول لك وش ماشي ووش واقف',
                'ينبهك على اللي قرب يخلص',
                'يقترح وش تطلب ووش تخفّض',
              ]
            : const [
                'What sells and what sits',
                'Warns before items run out',
                'What to reorder or discount',
              ],
      ),
    ]);
  }

  /// The side menu, first time it opens in Business.
  static Future<void> branches(BuildContext context) {
    _watchSwitch();
    final ar = _ar(context);
    return FyonaTour.maybeRun(context, 'branches_v2',
        delay: const Duration(milliseconds: 650), requireAnchor: 'drawer.branches', [
      TourStep(
        anchor: 'drawer.branches',
        art: (loop) => _Badge(loop, child: const Icon(Icons.account_tree_rounded, color: Colors.white, size: 24)),
        title: ar ? 'إدارة الفروع' : 'Branch management',
        points: ar
            ? const [
                'كل فرع له حساباته ومخزونه وموظفينه',
                'تتنقّل بين فروعك بضغطة',
                'تضيف فرع وتحدد مين يشتغل فيه',
              ]
            : const [
                'Each branch has its own accounts, stock and staff',
                'Switch branches in one tap',
                'Add a branch and choose who works in it',
              ],
      ),
    ]);
  }

  /// Personal side menu, first open: the Gold Wallet button (once).
  static Future<void> gold(BuildContext context) {
    final ar = _ar(context);
    return FyonaTour.maybeRun(context, 'gold_wallet_v1',
        delay: const Duration(milliseconds: 650), requireAnchor: 'drawer.gold', [
      TourStep(
        anchor: 'drawer.gold',
        art: (loop) => _Badge(loop, child: const Icon(Icons.workspace_premium_rounded, color: Color(0xFFF4E3A1), size: 26)),
        title: ar ? 'محفظة الذهب' : 'Gold Wallet',
        points: ar
            ? const [
                'سعر الذهب مباشر بكل العيارات وبعملتك',
                'سجّل ذهبك واعرف قيمته وربحك',
                'اسأل سارة: أبيع؟ أشتري؟',
              ]
            : const [
                'Live gold prices in every karat, in your currency',
                'Record your gold and see its value and gain',
                'Ask Sara: sell? buy?',
              ],
      ),
    ]);
  }

  static TourStep _sara(bool ar, String anchor, {required bool business, int? skipTo}) => TourStep(
        anchor: anchor,
        skipTo: skipTo,
        art: (loop) => _Badge(
          loop,
          child: ClipOval(child: Image.asset('assets/images/sara_avatar.jpg', width: 40, height: 40, fit: BoxFit.cover)),
        ),
        title: ar ? 'هذي سارة، تنفّذ مو بس ترد' : 'Sara does, not just answers',
        points: ar
            ? business
                ? const [
                    'أي طلب تقوله لها تنفّذه',
                    'تجيب لك أي تقرير عن شغلك',
                    'تفتح لك أي شاشة وتنصحك',
                  ]
                : const [
                    'تسجّل مصروفك وتفتح لك أي شاشة',
                    'تجاوبك عن فلوسك على طول',
                    'تنصحك كيف توفّر أكثر',
                  ]
            : business
                ? const [
                    'Any request you give her, she carries out',
                    'Any report on your business, ready',
                    'Opens any screen and gives advice',
                  ]
                : const [
                    'Records expenses and opens any screen',
                    'Answers about your money at once',
                    'Tips to save more',
                  ],
      );

  static TourStep _longPress(bool ar) => TourStep(
        art: (loop) => _PressBadge(loop),
        title: ar ? 'اضغط مطوّل وافهم أي زر' : 'Hold any button to learn it',
        points: ar
            ? const [
                'زر ما تعرف وش يسوي؟ اضغطه مطوّل',
                'يطلع لك شرح قصير وواضح',
                'الضغطة العادية تشتغل مثل ما هي',
              ]
            : const [
                'Not sure what a button does? Hold it',
                'A short, clear explanation appears',
                'A normal tap works as before',
              ],
      );
}

// ── Small moving icons ──────────────────────────────────────────────────────

/// A maroon disc that breathes, a soft ring passing, and [child] gently bobbing.
class _Badge extends StatelessWidget {
  const _Badge(this.loop, {required this.child});
  final Animation<double> loop;
  final Widget child;

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
        animation: loop,
        builder: (_, _) {
          final t = loop.value;
          final b = TourArtKit.breath(t);
          return Stack(alignment: Alignment.center, clipBehavior: Clip.none, children: [
            Container(
              width: 44 + 8 * t,
              height: 44 + 8 * t,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                border: Border.all(color: AppColors.primaryLight.withValues(alpha: (1 - t) * .6), width: 1.5),
              ),
            ),
            Container(
              width: 44,
              height: 44,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                gradient: const LinearGradient(
                  colors: [AppColors.primaryLight, AppColors.primaryDark],
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                ),
                boxShadow: [BoxShadow(color: AppColors.primary.withValues(alpha: .25 + .2 * b), blurRadius: 8 + 6 * b)],
              ),
              child: Transform.translate(offset: Offset(0, -1.5 * math.sin(2 * math.pi * t)), child: child),
            ),
          ]);
        },
      );
}

/// The Falcon gliding with slow wing beats.
class _FalconBadge extends StatelessWidget {
  const _FalconBadge(this.loop);
  final Animation<double> loop;

  @override
  Widget build(BuildContext context) => _Badge(
        loop,
        child: AnimatedBuilder(
          animation: loop,
          builder: (_, child) => Transform.scale(
            scaleY: 1 - .1 * math.sin(4 * math.pi * loop.value).abs(),
            child: child,
          ),
          child: Image.asset('assets/images/falcon_dark.png', width: 30, height: 30, fit: BoxFit.contain),
        ),
      );
}

/// A fingertip pressing and holding: the ring fills while it holds.
class _PressBadge extends StatelessWidget {
  const _PressBadge(this.loop);
  final Animation<double> loop;

  @override
  Widget build(BuildContext context) => _Badge(
        loop,
        child: AnimatedBuilder(
          animation: loop,
          builder: (_, _) {
            final hold = ((loop.value - .15) / .6).clamp(0.0, 1.0);
            return Stack(alignment: Alignment.center, children: [
              SizedBox(
                width: 32,
                height: 32,
                child: CircularProgressIndicator(
                  value: hold,
                  strokeWidth: 2,
                  color: Colors.white,
                  backgroundColor: Colors.white24,
                ),
              ),
              Transform.scale(
                scale: hold > 0 && hold < 1 ? .88 : 1,
                child: const Icon(Icons.touch_app_rounded, color: Colors.white, size: 20),
              ),
            ]);
          },
        ),
      );
}
