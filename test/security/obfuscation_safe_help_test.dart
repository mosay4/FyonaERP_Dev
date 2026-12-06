// Security round 06-12: release builds are obfuscated (--obfuscate), so class
// names read at run time become meaningless. The long-press help used to
// recognise Material's tap-target padding by its class name; it now uses a
// type/structure check. This test walks a gallery of every widget that owns a
// shifted box and proves the new check picks exactly the same render objects
// the old name check did (tests run unobfuscated, so names are real here).
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fyona_flutter/core/help/help_detector.dart';

void main() {
  testWidgets('tap-target padding is found by structure, exactly as by name',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        appBar: AppBar(title: const Text('t'), actions: [
          PopupMenuButton<int>(
            itemBuilder: (_) => const [PopupMenuItem(value: 1, child: Text('a'))],
          ),
        ]),
        body: ListView(children: [
          ElevatedButton(onPressed: () {}, child: const Text('e')),
          FilledButton(onPressed: () {}, child: const Text('f')),
          OutlinedButton(onPressed: () {}, child: const Text('o')),
          TextButton(onPressed: () {}, child: const Text('x')),
          TextButton(
            style: TextButton.styleFrom(tapTargetSize: MaterialTapTargetSize.shrinkWrap),
            onPressed: () {},
            child: const Text('s'),
          ),
          IconButton(onPressed: () {}, icon: const Icon(Icons.add)),
          RawMaterialButton(onPressed: () {}, child: const Text('r')),
          FloatingActionButton(onPressed: () {}, child: const Icon(Icons.add)),
          ToggleButtons(isSelected: const [true, false], onPressed: (_) {},
              children: const [Text('1'), Text('2')]),
          SegmentedButton<int>(
            segments: const [ButtonSegment(value: 1, label: Text('1')),
              ButtonSegment(value: 2, label: Text('2'))],
            selected: const {1},
            onSelectionChanged: (_) {},
          ),
          Switch(value: true, onChanged: (_) {}),
          Checkbox(value: true, onChanged: (_) {}),
          CupertinoSwitch(value: true, onChanged: (_) {}),
          const Padding(padding: EdgeInsets.all(4), child: Text('p')),
          const Align(child: Text('a')),
          const Baseline(baseline: 10, baselineType: TextBaseline.alphabetic, child: Text('b')),
          Semantics(container: true, child: const Padding(padding: EdgeInsets.all(2), child: Text('c'))),
          const ListTile(title: Text('l')),
          const CupertinoNavigationBar(middle: Text('n')),
        ]),
      ),
    ));
    await tester.tap(find.byType(PopupMenuButton<int>));
    await tester.pumpAndSettle();
    var byName = 0;
    var checked = 0;
    void walk(RenderObject o) {
      checked++;
      final named = o.runtimeType.toString() == '_RenderInputPadding';
      if (named) byName++;
      expect(HelpDetector.isTapTargetPadding(o), named, reason: '${o.runtimeType}');
      o.visitChildren(walk);
    }
    walk(tester.binding.renderViews.first);
    expect(byName, greaterThan(8), reason: 'gallery must contain the paddings');
    expect(checked, greaterThan(300));
  });
}
