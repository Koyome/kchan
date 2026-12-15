import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kchan/theme.dart';
import 'package:kchan/widgets/snowfall_overlay.dart';

void main() {
  test('SnowfallSimulation accumulates smoothly and settles naturally without ever emptying to zero', () {
    final sim = SnowfallSimulation(
      columns: 32,
      flakeCount: 38,
      residualBase: 3.0,
      maxPeakHeight: 12.0,
      maxAvgHeight: 8.0,
      seed: 42,
    );
    sim.configure(width: 390, height: 700, groundY: 700);

    final initialAvg = sim.averageHeight;
    expect(initialAvg, greaterThan(1.8));
    expect(initialAvg, lessThan(4.5));
    expect(sim.isSettling, isFalse);

    var sawGrowth = false;
    var sawSettling = false;
    var maxStepDrop = 0.0;
    var minObservedHeight = double.infinity;

    // Simulate up to 260 seconds at 30fps (dt = 1/30s) until a full accumulate -> settle cycle finishes.
    for (var step = 0; step < 30 * 260; step++) {
      final prevAvg = sim.averageHeight;
      sim.step(1.0 / 30.0);
      final curAvg = sim.averageHeight;
      if (curAvg > initialAvg + 2.5) sawGrowth = true;
      if (sim.isSettling) sawSettling = true;
      final drop = prevAvg - curAvg;
      if (drop > maxStepDrop) maxStepDrop = drop;
      if (sim.minHeight < minObservedHeight) minObservedHeight = sim.minHeight;
      if (sim.resetCycles >= 1) break;
    }

    expect(sawGrowth, isTrue, reason: 'Snow should accumulate over time');
    expect(sawSettling, isTrue, reason: 'Snow should smoothly enter natural settling');
    expect(sim.resetCycles, greaterThanOrEqualTo(1), reason: 'Settling should finish a full cycle');
    // Partial reset invariant: never drops to 0, keeps a natural residual snow layer.
    expect(minObservedHeight, greaterThanOrEqualTo(1.5));
    expect(sim.averageHeight, greaterThanOrEqualTo(2.0));
    expect(sim.averageHeight, lessThanOrEqualTo(4.6));
    // Smoothness invariant: no abrupt frame jump during reset.
    expect(maxStepDrop, lessThan(0.25));
  });

  testWidgets('SnowfallOverlay ignores pointers, pauses when inactive/backgrounded, and toggles off cleanly',
      (tester) async {
    var tapped = false;
    final sim = SnowfallSimulation(flakeCount: 24, seed: 7);

    Widget buildHost({required bool enabled, required bool active}) => MaterialApp(
          theme: K.dark(),
          home: Scaffold(
            body: Stack(
              children: [
                Center(
                  child: ElevatedButton(
                    onPressed: () => tapped = true,
                    child: const Text('Tap Me'),
                  ),
                ),
                Positioned.fill(
                  child: SnowfallOverlay(
                    enabled: enabled,
                    active: active,
                    simulation: sim,
                  ),
                ),
              ],
            ),
            bottomNavigationBar: FrostedNavBarShell(
              enabled: enabled,
              child: NavigationBar(
                selectedIndex: 0,
                destinations: const [
                  NavigationDestination(icon: Icon(Icons.star), label: '推荐'),
                  NavigationDestination(icon: Icon(Icons.person), label: '我的'),
                ],
              ),
            ),
          ),
        );

    await tester.pumpWidget(buildHost(enabled: true, active: true));
    await tester.pump(const Duration(milliseconds: 120));
    expect(sim.elapsed, greaterThan(0));

    // Overlay never blocks taps on underlying UI.
    await tester.tap(find.text('Tap Me'));
    expect(tapped, isTrue);

    // Pausing when inactive (e.g., PlayerPage opened) freezes simulation completely.
    await tester.pumpWidget(buildHost(enabled: true, active: false));
    final pausedElapsed = sim.elapsed;
    await tester.pump(const Duration(milliseconds: 200));
    expect(sim.elapsed, equals(pausedElapsed));

    // App background lifecycle pauses simulation even while active=true.
    await tester.pumpWidget(buildHost(enabled: true, active: true));
    await tester.pump(const Duration(milliseconds: 80));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    final bgElapsed = sim.elapsed;
    await tester.pump(const Duration(milliseconds: 200));
    expect(sim.elapsed, equals(bgElapsed));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();

    // Disabling snowfall removes the overlay cleanly.
    await tester.pumpWidget(buildHost(enabled: false, active: true));
    await tester.pump();
    expect(find.byType(RepaintBoundary), findsWidgets);
    final offElapsed = sim.elapsed;
    await tester.pump(const Duration(milliseconds: 200));
    expect(sim.elapsed, equals(offElapsed));
  });
}
