import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

/// 轻量级飘雪与高细节粉雪积雪物理引擎（纯计算、零每帧堆分配、可独立单测）。
///
/// 视觉与物理特性：
/// - 极细微雪粒（0.65~1.5px 晶莹小点）分三层景深轻盈飘落，无厚重光斑；
/// - 96 列高细度 1D 高度场（手机端约 4px/列），保留真实粉雪的自然微颗粒起伏轮廓；
/// - 积雪达到阈值后进入约 7~9 秒的自然压实/融化回落阶段，平滑回落至约 3px 的
///   自然起伏残雪层（永不完全清空、无瞬间跳变），随后继续柔和累积。
class SnowfallSimulation {
  SnowfallSimulation({
    this.columns = 96,
    int flakeCount = 46,
    this.residualBase = 3.2,
    this.maxPeakHeight = 14.0,
    this.maxAvgHeight = 8.8,
    int seed = 20261215,
  })  : _rng = math.Random(seed),
        _flakeCount = flakeCount.clamp(16, 72),
        _heights = Float64List(columns),
        _scratch = Float64List(columns),
        _residualTarget = Float64List(columns),
        _x = Float64List(flakeCount.clamp(16, 72)),
        _y = Float64List(flakeCount.clamp(16, 72)),
        _radius = Float64List(flakeCount.clamp(16, 72)),
        _vy = Float64List(flakeCount.clamp(16, 72)),
        _swayAmp = Float64List(flakeCount.clamp(16, 72)),
        _swayFreq = Float64List(flakeCount.clamp(16, 72)),
        _phase = Float64List(flakeCount.clamp(16, 72)),
        _alpha = Float64List(flakeCount.clamp(16, 72)),
        _depth = Uint8List(flakeCount.clamp(16, 72)) {
    _generateResidualContour();
    for (var i = 0; i < columns; i++) {
      _heights[i] = _residualTarget[i];
    }
  }

  final int columns;
  final double residualBase;
  final double maxPeakHeight;
  final double maxAvgHeight;
  final math.Random _rng;
  final int _flakeCount;

  final Float64List _heights;
  final Float64List _scratch;
  final Float64List _residualTarget;

  final Float64List _x;
  final Float64List _y;
  final Float64List _radius;
  final Float64List _vy;
  final Float64List _swayAmp;
  final Float64List _swayFreq;
  final Float64List _phase;
  final Float64List _alpha;
  final Uint8List _depth; // 0=far, 1=mid, 2=near

  double _width = 0;
  double _height = 0;
  double _groundY = 0;
  double _leftInset = 0;
  double _rightInset = 0;
  bool _initialized = false;

  double _elapsed = 0;
  bool _settling = false;
  double _settlingPeakAvg = 0;
  int _resetCycles = 0;

  int get flakeCount => _flakeCount;
  double get width => _width;
  double get height => _height;
  double get groundY => _groundY;
  double get horizontalInset => _leftInset;
  double get leftInset => _leftInset;
  double get rightInset => _rightInset;
  bool get isSettling => _settling;
  int get resetCycles => _resetCycles;
  double get elapsed => _elapsed;

  Float64List get heights => _heights;
  Float64List get x => _x;
  Float64List get y => _y;
  Float64List get radius => _radius;
  Float64List get alpha => _alpha;
  Uint8List get depth => _depth;

  double get averageHeight {
    var sum = 0.0;
    for (var i = 0; i < columns; i++) {
      sum += _heights[i];
    }
    return sum / columns;
  }

  double get maxHeight {
    var m = 0.0;
    for (var i = 0; i < columns; i++) {
      if (_heights[i] > m) m = _heights[i];
    }
    return m;
  }

  double get minHeight {
    var m = double.infinity;
    for (var i = 0; i < columns; i++) {
      if (_heights[i] < m) m = _heights[i];
    }
    return m.isFinite ? m : 0;
  }

  double get settlingIntensity {
    if (!_settling) return 0;
    final avg = averageHeight;
    final denom = math.max(1.0, _settlingPeakAvg - residualBase);
    final t = ((avg - residualBase) / denom).clamp(0.0, 1.0);
    return math.sin(t * math.pi).clamp(0.0, 1.0);
  }

  /// 生成多频自然起伏的粉雪残雪轮廓（低频雪丘 + 高频微颗粒起伏，永不归零）。
  void _generateResidualContour() {
    final p1 = _rng.nextDouble() * math.pi * 2;
    final p2 = _rng.nextDouble() * math.pi * 2;
    final p3 = _rng.nextDouble() * math.pi * 2;
    final p4 = _rng.nextDouble() * math.pi * 2;
    final f1 = 2.2 + _rng.nextDouble() * 1.4;
    final f2 = 6.0 + _rng.nextDouble() * 2.5;
    final f3 = 14.5 + _rng.nextDouble() * 5.0;
    final f4 = 27.0 + _rng.nextDouble() * 8.0;
    for (var i = 0; i < columns; i++) {
      final u = i / (columns - 1);
      final macro = math.sin(u * math.pi * f1 + p1) * 0.65 +
          math.cos(u * math.pi * f2 + p2) * 0.38;
      final grain = math.sin(u * math.pi * f3 + p3) * 0.26 +
          math.cos(u * math.pi * f4 + p4) * 0.16;
      final edgeTaper = (_leftInset > 0 || _rightInset > 0)
          ? math.sin(u * math.pi).clamp(0.28, 1.0)
          : 1.0;
      _residualTarget[i] =
          ((residualBase + macro + grain) * edgeTaper).clamp(1.7, residualBase + 1.8);
    }
  }

  void configure({
    required double width,
    required double height,
    required double groundY,
    double horizontalInset = 0,
    double? rightInset,
  }) {
    if (width <= 0 || height <= 0) return;
    final clampedGround = groundY.clamp(24.0, height);
    final clampedLeft = horizontalInset.clamp(0.0, width * 0.30);
    final clampedRight = (rightInset ?? horizontalInset).clamp(0.0, width * 0.30);

    if (!_initialized) {
      _width = width;
      _height = height;
      _groundY = clampedGround;
      _leftInset = clampedLeft;
      _rightInset = clampedRight;
      _initialized = true;
      _generateResidualContour();
      for (var i = 0; i < columns; i++) {
        _heights[i] = _residualTarget[i];
      }
      for (var i = 0; i < _flakeCount; i++) {
        _spawnFlake(i, randomY: true);
      }
      return;
    }

    if ((_width - width).abs() > 0.5 || (_groundY - clampedGround).abs() > 0.5) {
      final sx = width / _width;
      final sy = clampedGround / math.max(1.0, _groundY);
      for (var i = 0; i < _flakeCount; i++) {
        _x[i] = (_x[i] * sx).clamp(0.0, width);
        _y[i] = (_y[i] * sy).clamp(-20.0, clampedGround);
      }
    }
    _width = width;
    _height = height;
    _groundY = clampedGround;
    if ((_leftInset - clampedLeft).abs() > 0.5 || (_rightInset - clampedRight).abs() > 0.5) {
      _leftInset = clampedLeft;
      _rightInset = clampedRight;
      _generateResidualContour();
    }
  }

  void _spawnFlake(int i, {required bool randomY}) {
    final roll = _rng.nextDouble();
    final int layer;
    if (roll < 0.50) {
      layer = 0; // far: pin-fine frost speck
      _radius[i] = 0.55 + _rng.nextDouble() * 0.35;
      _vy[i] = 16 + _rng.nextDouble() * 8;
      _swayAmp[i] = 3.5 + _rng.nextDouble() * 4.5;
      _alpha[i] = 0.28 + _rng.nextDouble() * 0.22;
    } else if (roll < 0.86) {
      layer = 1; // mid: crisp tiny snow crystal
      _radius[i] = 0.85 + _rng.nextDouble() * 0.42;
      _vy[i] = 24 + _rng.nextDouble() * 11;
      _swayAmp[i] = 6 + _rng.nextDouble() * 7;
      _alpha[i] = 0.52 + _rng.nextDouble() * 0.24;
    } else {
      layer = 2; // near: slightly brighter crisp snow dot (no bulky halo)
      _radius[i] = 1.20 + _rng.nextDouble() * 0.40;
      _vy[i] = 34 + _rng.nextDouble() * 12;
      _swayAmp[i] = 8.5 + _rng.nextDouble() * 8;
      _alpha[i] = 0.74 + _rng.nextDouble() * 0.20;
    }
    _depth[i] = layer;
    _swayFreq[i] = 0.55 + _rng.nextDouble() * 0.85;
    _phase[i] = _rng.nextDouble() * math.pi * 2;
    _x[i] = _rng.nextDouble() * _width;
    _y[i] = randomY
        ? _rng.nextDouble() * math.max(1.0, _groundY - residualBase - 4)
        : -_radius[i] * 2 - _rng.nextDouble() * 22;
  }

  double heightAtX(double px) {
    final spanW = _width - _leftInset - _rightInset;
    if (spanW <= 1) return 0;
    final u = (px - _leftInset) / spanW;
    if (u < 0 || u > 1) return 0;
    final pos = u * (columns - 1);
    final idx = pos.floor().clamp(0, columns - 2);
    final frac = pos - idx;
    return _heights[idx] * (1 - frac) + _heights[idx + 1] * frac;
  }

  void _deposit(double px, double radius) {
    final spanW = _width - _leftInset - _rightInset;
    if (spanW <= 1) return;
    final u = (px - _leftInset) / spanW;
    if (u < 0 || u > 1) return;
    final center = (u * (columns - 1)).round().clamp(0, columns - 1);

    // 5-tap 细腻粉雪堆叠核（在 96 列上形成自然蓬松的小雪丘起伏）
    const kernel = <double>[0.08, 0.22, 0.40, 0.22, 0.08];
    final scale = _settling ? 0.10 : 1.0;
    final jitter = 0.80 + _rng.nextDouble() * 0.45;
    final amount = (0.78 + radius * 0.46) * jitter * scale;
    final hardCap = maxPeakHeight + 2.0;
    for (var k = -2; k <= 2; k++) {
      final idx = center + k;
      if (idx < 0 || idx >= columns) continue;
      final next = _heights[idx] + amount * kernel[k + 2];
      _heights[idx] = next > hardCap ? hardCap : next;
    }
  }

  /// 推进一步物理模拟（单位：秒）。
  void step(double rawDt) {
    if (!_initialized || _width <= 0 || _groundY <= 0) return;
    final dt = rawDt.clamp(0.0, 0.065);
    if (dt <= 0) return;

    _elapsed += dt;
    final wind = math.sin(_elapsed * 0.26) * 7.5 + math.sin(_elapsed * 0.10 + 1.4) * 3.5;

    for (var i = 0; i < _flakeCount; i++) {
      final layer = _depth[i];
      final depthWind = layer == 0 ? 0.55 : (layer == 1 ? 0.85 : 1.15);
      final vx = wind * depthWind +
          math.cos(_elapsed * _swayFreq[i] + _phase[i]) * _swayAmp[i];
      var nx = _x[i] + vx * dt;
      if (nx < -4) {
        nx += _width + 8;
      } else if (nx > _width + 4) {
        nx -= _width + 8;
      }
      _x[i] = nx;

      final ny = _y[i] + _vy[i] * dt;
      final overSpan = nx >= _leftInset && nx <= (_width - _rightInset);
      if (overSpan) {
        final surfaceY = _groundY - heightAtX(nx);
        if (ny >= surfaceY) {
          _deposit(nx, _radius[i]);
          _spawnFlake(i, randomY: false);
        } else {
          _y[i] = ny;
        }
      } else {
        // 浮空胶囊导航栏两侧空隙里的雪花自然飘落至屏幕底部，不在半空截断
        if (ny >= _height + 2) {
          _spawnFlake(i, randomY: false);
        } else {
          _y[i] = ny;
        }
      }
    }

    // 极轻的侧向塌落平滑：既防尖刺又保留真实粉雪的细密颗粒凹凸
    final diffRate = (_settling ? 0.90 : 0.09) * dt;
    for (var i = 0; i < columns; i++) {
      final left = i > 0 ? _heights[i - 1] : _heights[i];
      final right = i < columns - 1 ? _heights[i + 1] : _heights[i];
      final avgNeighbor = (left + right) * 0.5;
      _scratch[i] = _heights[i] + (avgNeighbor - _heights[i]) * diffRate;
    }
    for (var i = 0; i < columns; i++) {
      _heights[i] = _scratch[i];
    }

    // 自然压实 / 融化回落状态机（永不完全清空）
    if (!_settling) {
      final avg = averageHeight;
      final peak = maxHeight;
      if (avg >= maxAvgHeight || peak >= maxPeakHeight) {
        _settling = true;
        _settlingPeakAvg = avg;
        _generateResidualContour();
      }
    } else {
      final ease = 1.0 - math.exp(-dt * 0.42);
      var maxDiff = 0.0;
      for (var i = 0; i < columns; i++) {
        final target = _residualTarget[i];
        final cur = _heights[i];
        final next = cur > target
            ? cur + (target - cur) * ease
            : cur + (target - cur) * (ease * 0.6);
        _heights[i] = next;
        final d = (next - target).abs();
        if (d > maxDiff) maxDiff = d;
      }
      if (maxDiff <= 0.35) {
        _settling = false;
        _resetCycles++;
      }
    }
  }
}

/// 顶层非交互式飘雪 + 底部导航栏自然粉雪堆积层。
///
/// 省电策略：
/// 1. 30fps 智能限频（高刷屏省去 75% 无感重绘）；
/// 2. 独立 `RepaintBoundary` + `CustomPainter(repaint: controller)`，动画期间零 Widget rebuild；
/// 3. 无任何 GPU 模糊着色器（零 `MaskFilter.blur` / `BackdropFilter`）；
/// 4. 进入播放器/详情页等子路由（`active == false`）、切后台、或系统开启减弱动态效果时，
///    自动彻底停止 Ticker（CPU/GPU 占用归零）。
class SnowfallOverlay extends StatefulWidget {
  const SnowfallOverlay({
    super.key,
    required this.enabled,
    this.active = true,
    this.groundInsetBottom = 0,
    this.horizontalInset = 0,
    this.rightInset,
    this.drawSnowdrift = true,
    this.onDriftChanged,
    this.lowPower = false,
    this.simulation,
  });

  final bool enabled;
  final bool active;
  final double groundInsetBottom;
  final double horizontalInset;
  final double? rightInset;

  /// 当原生 iOS 液态玻璃导航栏自行在顶层绘制积雪丘时，置为 false 避免底层重复绘制。
  final bool drawSnowdrift;

  /// 节流回调（约 300ms/次）：把当前积雪高度数组同步给原生导航栏顶层渲染。
  final ValueChanged<Float32List>? onDriftChanged;

  final bool lowPower;
  final SnowfallSimulation? simulation;

  @override
  State<SnowfallOverlay> createState() => _SnowfallOverlayState();
}

class _SnowfallOverlayState extends State<SnowfallOverlay>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  static const int _kFrameIntervalMs = 33;

  late final SnowfallSimulation _sim;
  late final _SnowTickNotifier _repaint = _SnowTickNotifier();
  late final Ticker _ticker;

  Duration _lastTick = Duration.zero;
  int _lastPaintMs = -1000;
  int _lastDriftEmitMs = -1000;
  Float32List? _driftBuffer;
  bool _appResumed = true;
  bool _reduceMotion = false;

  @override
  void initState() {
    super.initState();
    _sim = widget.simulation ??
        SnowfallSimulation(flakeCount: widget.lowPower ? 30 : 46);
    WidgetsBinding.instance.addObserver(this);
    _ticker = createTicker(_onTick);
    _syncTicker();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final reduce = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    if (reduce != _reduceMotion) {
      _reduceMotion = reduce;
      _syncTicker();
    }
  }

  @override
  void didUpdateWidget(covariant SnowfallOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.enabled != widget.enabled || oldWidget.active != widget.active) {
      _syncTicker();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final resumed = state == AppLifecycleState.resumed;
    if (resumed != _appResumed) {
      _appResumed = resumed;
      _syncTicker();
    }
  }

  bool get _shouldAnimate =>
      widget.enabled && widget.active && _appResumed && !_reduceMotion;

  void _syncTicker() {
    if (_shouldAnimate) {
      if (!_ticker.isActive) {
        _lastTick = Duration.zero;
        _lastPaintMs = -1000;
        _lastDriftEmitMs = -1000;
        _ticker.start();
      }
    } else if (_ticker.isActive) {
      _ticker.stop();
    }
  }

  void _onTick(Duration elapsed) {
    if (!_shouldAnimate) {
      _ticker.stop();
      return;
    }
    final ms = elapsed.inMilliseconds;
    if (_lastPaintMs >= 0 && ms - _lastPaintMs < _kFrameIntervalMs) {
      return;
    }
    final dt = _lastTick == Duration.zero
        ? 0.033
        : (elapsed - _lastTick).inMicroseconds / 1000000.0;
    _lastTick = elapsed;
    _lastPaintMs = ms;

    _sim.step(dt);
    _repaint.pulse();
    _maybeEmitDrift(ms);
  }

  void _maybeEmitDrift(int elapsedMs, {bool force = false}) {
    final cb = widget.onDriftChanged;
    if (cb == null) return;
    final interval = _sim.isSettling ? 160 : 360;
    if (!force && _lastDriftEmitMs >= 0 && elapsedMs - _lastDriftEmitMs < interval) {
      return;
    }
    _lastDriftEmitMs = elapsedMs;
    final n = _sim.columns;
    final buf = (_driftBuffer != null && _driftBuffer!.length == n)
        ? _driftBuffer!
        : (_driftBuffer = Float32List(n));
    final h = _sim.heights;
    for (var i = 0; i < n; i++) {
      buf[i] = h[i];
    }
    cb(buf);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _ticker.dispose();
    _repaint.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.enabled) return const SizedBox.shrink();
    final dark = Theme.of(context).brightness == Brightness.dark;
    return IgnorePointer(
      ignoring: true,
      child: RepaintBoundary(
        child: LayoutBuilder(
          builder: (context, constraints) {
            final w = constraints.maxWidth;
            final h = constraints.maxHeight;
            if (w <= 0 || h <= 0) return const SizedBox.shrink();
            final groundY = (h - widget.groundInsetBottom).clamp(24.0, h);
            _sim.configure(
              width: w,
              height: h,
              groundY: groundY,
              horizontalInset: widget.horizontalInset,
              rightInset: widget.rightInset,
            );
            if (widget.onDriftChanged != null && _lastDriftEmitMs < 0) {
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (mounted && widget.enabled) {
                  _maybeEmitDrift(0, force: true);
                }
              });
            }
            return CustomPaint(
              size: Size(w, h),
              painter: _SnowfallPainter(
                sim: _sim,
                repaint: _repaint,
                dark: dark,
                staticOnly: _reduceMotion,
                drawSnowdrift: widget.drawSnowdrift,
              ),
            );
          },
        ),
      ),
    );
  }
}

class _SnowTickNotifier extends ChangeNotifier {
  void pulse() => notifyListeners();
}

class _SnowfallPainter extends CustomPainter {
  _SnowfallPainter({
    required this.sim,
    required Listenable repaint,
    required this.dark,
    required this.staticOnly,
    required this.drawSnowdrift,
  }) : super(repaint: repaint);

  final SnowfallSimulation sim;
  final bool dark;
  final bool staticOnly;
  final bool drawSnowdrift;

  final Paint _flakePaint = Paint()..style = PaintingStyle.fill;
  final Paint _driftFillPaint = Paint()..style = PaintingStyle.fill;
  final Paint _driftLightEdgePaint = Paint()
    ..style = PaintingStyle.stroke
    ..strokeWidth = 0.65
    ..strokeCap = StrokeCap.round
    ..strokeJoin = StrokeJoin.round;

  final Path _driftPath = Path();
  final Path _rimPath = Path();

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 0 || size.height <= 0) return;

    // 1. 极细晶莹雪粒（克制无光斑，纯小点质感）
    if (!staticOnly) {
      final count = sim.flakeCount;
      final xs = sim.x;
      final ys = sim.y;
      final rs = sim.radius;
      final alphas = sim.alpha;
      final depths = sim.depth;

      final flakeColor = dark ? const Color(0xFFF3F8FF) : const Color(0xFF7FA6C9);
      const lightCenter = Color(0xFFF6FBFF);

      for (var i = 0; i < count; i++) {
        final y = ys[i];
        if (y < -4 || y > size.height + 2) continue;
        final x = xs[i];
        final r = rs[i];
        final a = alphas[i];
        final layer = depths[i];

        _flakePaint.color = flakeColor.withValues(alpha: dark ? a : (a * 0.72));
        canvas.drawCircle(Offset(x, y), r, _flakePaint);

        // 浅色模式下给中近景雪粒补极细高光芯，避免白底显灰
        if (!dark && layer >= 1 && r >= 0.9) {
          _flakePaint.color = lightCenter.withValues(alpha: a * 0.85);
          canvas.drawCircle(Offset(x, y), r * 0.52, _flakePaint);
        }
      }
    }

    // 2. 高细度自然粉雪雪丘（哑光粉雪质感，无塑料高光描边）
    if (drawSnowdrift) {
      _paintSnowdrift(canvas, size);
    }
  }

  void _paintSnowdrift(Canvas canvas, Size size) {
    final n = sim.columns;
    if (n < 4) return;
    final heights = sim.heights;
    final left = sim.leftInset;
    final spanW = size.width - left - sim.rightInset;
    if (spanW <= 4) return;
    final baseY = sim.groundY;
    final dx = spanW / (n - 1);

    // 两侧自然贴边收落（浮空胶囊时收落更宽，整条导航栏时仅最边角微收）
    final taperCols = left > 0.5 ? 5 : 2;
    double yAt(int i) {
      var h = heights[i];
      if (i < taperCols) {
        final t = i / taperCols;
        h *= t * t * (3 - 2 * t);
      } else if (i > n - 1 - taperCols) {
        final t = (n - 1 - i) / taperCols;
        h *= t * t * (3 - 2 * t);
      }
      return baseY - math.max(0.0, h);
    }

    _driftPath.reset();
    _rimPath.reset();
    final firstY = yAt(0);
    _driftPath.moveTo(left, baseY + 1.0);
    _driftPath.lineTo(left, firstY);
    _rimPath.moveTo(left, firstY);

    for (var i = 0; i < n - 1; i++) {
      final x0 = left + i * dx;
      final y0 = yAt(i);
      final x1 = left + (i + 1) * dx;
      final y1 = yAt(i + 1);
      final mx = (x0 + x1) * 0.5;
      final my = (y0 + y1) * 0.5;
      _driftPath.quadraticBezierTo(x0, y0, mx, my);
      _rimPath.quadraticBezierTo(x0, y0, mx, my);
    }
    final lastX = left + spanW;
    final lastY = yAt(n - 1);
    _driftPath.lineTo(lastX, lastY);
    _driftPath.lineTo(lastX, baseY + 1.0);
    _driftPath.close();
    _rimPath.lineTo(lastX, lastY);

    final topBound = baseY - math.max(sim.maxHeight, 5.0) - 1;
    // 哑光粉雪竖向微明暗：顶面清白蓬松，底部略冷微压暗（像真实落在暗面上的雪粉）
    _driftFillPaint.shader = LinearGradient(
      begin: Alignment.topCenter,
      end: Alignment.bottomCenter,
      stops: const [0.0, 0.58, 1.0],
      colors: dark
          ? const [
              Color(0xF5EBF3FC),
              Color(0xF0DCE9F6),
              Color(0xE8C2D6EB),
            ]
          : const [
              Color(0xFAFFFFFF),
              Color(0xF4EAF3FC),
              Color(0xEAD2E3F4),
            ],
    ).createShader(Rect.fromLTRB(left, topBound, lastX, baseY + 1));
    canvas.drawPath(_driftPath, _driftFillPaint);

    // 浅色模式下需要极淡轮廓区分白雪与白纸底；深色模式保持哑光粉雪边
    if (!dark) {
      _driftLightEdgePaint.color = const Color(0x7898B8D6);
      canvas.drawPath(_rimPath, _driftLightEdgePaint);
    } else if (sim.settlingIntensity > 0.05) {
      _driftLightEdgePaint.color =
          const Color(0xFFFFFFFF).withValues(alpha: sim.settlingIntensity * 0.16);
      canvas.drawPath(_rimPath, _driftLightEdgePaint);
    }
  }

  @override
  bool shouldRepaint(covariant _SnowfallPainter oldDelegate) =>
      oldDelegate.dark != dark ||
      oldDelegate.staticOnly != staticOnly ||
      oldDelegate.drawSnowdrift != drawSnowdrift;
}

/// 底部导航栏「窗花冰霜」冰封包裹层（纯静态 RepaintBoundary 矢量纹理，0 额外帧刷新耗电）。
///
/// 还原真实玻璃结霜质感：
/// 1. 左右两角与顶边渗入的冰霜薄雾（中间导航图标区保持通透清晰）；
/// 2. 确定性 60° 树枝状冰晶霜针（从四角与顶边自然生长的分叉霜丝）；
/// 3. 随角落密度递减的数百颗微细冰霜粉尘颗粒，呈现真实冻霜肌理。
class FrostedNavBarShell extends StatelessWidget {
  const FrostedNavBarShell({
    super.key,
    required this.enabled,
    required this.child,
  });

  final bool enabled;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    if (!enabled) {
      return Container(
        decoration: BoxDecoration(
          border: Border(top: BorderSide(color: cs.outlineVariant, width: .8)),
        ),
        child: child,
      );
    }

    final dark = Theme.of(context).brightness == Brightness.dark;
    return Stack(
      children: [
        Container(
          decoration: BoxDecoration(
            border: Border(
              top: BorderSide(
                color: dark ? const Color(0x66C7E1FA) : const Color(0x9995B9D8),
                width: 0.9,
              ),
            ),
          ),
          child: child,
        ),
        // 全高非交互式静态冰霜纹理层：集中在左右边角与顶边，中间通透，零每帧重绘耗电
        Positioned.fill(
          child: IgnorePointer(
            child: RepaintBoundary(
              child: ClipRect(
                child: CustomPaint(
                  painter: _WindowpaneFrostPainter(dark: dark),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _WindowpaneFrostPainter extends CustomPainter {
  const _WindowpaneFrostPainter({required this.dark});
  final bool dark;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    if (w <= 0 || h <= 0) return;

    // 1. 两侧角落与顶边的薄雾霜晕（左右重、中间轻，绝不遮挡导航图标文字）
    final rightHazeRect = Rect.fromLTWH(w * 0.56, -h * 0.25, w * 0.56, h * 1.65);
    canvas.drawRect(
      Offset.zero & size,
      Paint()
        ..shader = RadialGradient(
          center: const Alignment(0.92, -0.15),
          radius: 0.85,
          stops: const [0.0, 0.42, 0.78, 1.0],
          colors: dark
              ? const [
                  Color(0x36CBE4FC),
                  Color(0x1B9BC2E8),
                  Color(0x085A82AA),
                  Color(0x00000000),
                ]
              : const [
                  Color(0x58B4D4F0),
                  Color(0x2CD1E6F8),
                  Color(0x10E3F0FA),
                  Color(0x00FFFFFF),
                ],
        ).createShader(rightHazeRect),
    );

    final leftHazeRect = Rect.fromLTWH(-w * 0.12, -h * 0.20, w * 0.48, h * 1.55);
    canvas.drawRect(
      Offset.zero & size,
      Paint()
        ..shader = RadialGradient(
          center: const Alignment(-0.88, 0.20),
          radius: 0.82,
          stops: const [0.0, 0.45, 0.82, 1.0],
          colors: dark
              ? const [
                  Color(0x2CC4E0FA),
                  Color(0x148FB8E0),
                  Color(0x05547BA3),
                  Color(0x00000000),
                ]
              : const [
                  Color(0x4CB6D6F2),
                  Color(0x22D2E7F8),
                  Color(0x0AE6F2FB),
                  Color(0x00FFFFFF),
                ],
        ).createShader(leftHazeRect),
    );

    // 顶边极轻冷霜过渡带（与上方积雪自然衔接）
    canvas.drawRect(
      Rect.fromLTWH(0, 0, w, math.min(20.0, h * 0.34)),
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: dark
              ? const [Color(0x28D4E9FC), Color(0x00000000)]
              : const [Color(0x4CBAD7F0), Color(0x00FFFFFF)],
        ).createShader(Rect.fromLTWH(0, 0, w, math.min(20.0, h * 0.34))),
    );

    // 2. 树枝状 60° 窗花冰晶霜针（固定种子确定性生成，静态一次绘制）
    final rng = math.Random(20260119);
    final crystalPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round;
    final needleBase = dark ? const Color(0xFFEAF5FF) : const Color(0xFF7CA7CE);
    const needleHi = Color(0xFFFFFFFF);

    void drawFrostBranch(
      Offset origin,
      double angle,
      double length,
      int depth,
      double opacity,
      double width,
    ) {
      if (length < 2.2 || opacity < 0.03) return;
      final end = Offset(
        origin.dx + math.cos(angle) * length,
        origin.dy + math.sin(angle) * length,
      );
      crystalPaint
        ..strokeWidth = width
        ..color = needleBase.withValues(alpha: opacity);
      canvas.drawLine(origin, end, crystalPaint);
      if (!dark && depth == 0) {
        crystalPaint
          ..strokeWidth = width * 0.55
          ..color = needleHi.withValues(alpha: opacity * 0.85);
        canvas.drawLine(
          Offset(origin.dx, origin.dy + 0.4),
          Offset(end.dx, end.dy + 0.4),
          crystalPaint,
        );
      }

      if (depth >= 2) return;
      final subBranches = depth == 0 ? 3 : 2;
      for (var s = 1; s <= subBranches; s++) {
        final t = s / (subBranches + 0.55);
        final pivot = Offset(
          origin.dx + (end.dx - origin.dx) * t,
          origin.dy + (end.dy - origin.dy) * t,
        );
        final subLen = length * (0.46 - t * 0.14) * (0.8 + rng.nextDouble() * 0.35);
        const spread = 0.58; // ~33°~60° 冰晶分叉角
        for (final sign in const [-1.0, 1.0]) {
          if (rng.nextDouble() < 0.22) continue;
          drawFrostBranch(
            pivot,
            angle + sign * (spread + (rng.nextDouble() - 0.5) * 0.16),
            subLen,
            depth + 1,
            opacity * 0.72,
            width * 0.72,
          );
        }
      }
    }

    // 右上角 / 右边主霜花簇（紧贴边角生长，绝不遮挡「我的」图标）
    final rightOrigins = <({double x, double y, double a, double l, double op})>[
      (x: w - 1, y: 1, a: 2.34, l: math.min(38.0, h * 0.56), op: dark ? 0.26 : 0.38),
      (x: w - 10, y: 0, a: 1.92, l: math.min(28.0, h * 0.42), op: dark ? 0.22 : 0.32),
      (x: w - 26, y: 0, a: 1.66, l: math.min(22.0, h * 0.34), op: dark ? 0.18 : 0.26),
      (x: w - 44, y: 0, a: 1.48, l: math.min(16.0, h * 0.24), op: dark ? 0.13 : 0.20),
      (x: w - 1, y: h * 0.36, a: 2.74, l: math.min(32.0, h * 0.48), op: dark ? 0.21 : 0.30),
      (x: w - 1, y: h * 0.72, a: 3.04, l: math.min(24.0, h * 0.36), op: dark ? 0.17 : 0.24),
      (x: w - 14, y: h - 1, a: 3.74, l: math.min(22.0, h * 0.34), op: dark ? 0.16 : 0.24),
    ];
    for (final o in rightOrigins) {
      drawFrostBranch(Offset(o.x, o.y), o.a, o.l, 0, o.op, 0.50);
    }

    // 左下角 / 左上角呼应霜花簇（细腻克制，绝不遮挡「推荐」图标）
    final leftOrigins = <({double x, double y, double a, double l, double op})>[
      (x: 1, y: h - 1, a: -0.66, l: math.min(32.0, h * 0.48), op: dark ? 0.22 : 0.32),
      (x: 14, y: h - 1, a: -1.04, l: math.min(22.0, h * 0.34), op: dark ? 0.17 : 0.25),
      (x: 1, y: h * 0.52, a: -0.22, l: math.min(22.0, h * 0.34), op: dark ? 0.15 : 0.22),
      (x: 1, y: 2, a: 0.74, l: math.min(24.0, h * 0.36), op: dark ? 0.18 : 0.26),
      (x: 18, y: 0, a: 1.24, l: math.min(16.0, h * 0.24), op: dark ? 0.14 : 0.21),
    ];
    for (final o in leftOrigins) {
      drawFrostBranch(Offset(o.x, o.y), o.a, o.l, 0, o.op, 0.46);
    }

    // 3. 角落密集、向中间自然淡出的微细冰霜粉尘颗粒（复刻冻霜颗粒肌理）
    final dustPaint = Paint()..style = PaintingStyle.fill;
    final dustColor = dark ? const Color(0xFFEAF4FF) : const Color(0xFF7CA5C9);
    const totalSpecks = 360;
    for (var i = 0; i < totalSpecks; i++) {
      final isRight = i < 225; // 右侧略密、左侧次之，自然非对称
      // 三次方分布让霜粒高度聚拢在角落与外缘，向内丝滑消散
      final t = rng.nextDouble();
      final distFromEdge = t * t * (isRight ? w * 0.30 : w * 0.23);
      final px = isRight ? (w - distFromEdge) : distFromEdge;
      final py = rng.nextDouble() * h;
      final cornerBias = isRight
          ? 1.0 - (py / h) * 0.26
          : 0.52 + (py / h) * 0.48;
      final edgeFade = (1.0 - t).clamp(0.0, 1.0);
      final alpha = (0.06 + rng.nextDouble() * (dark ? 0.38 : 0.40)) *
          edgeFade *
          cornerBias;
      if (alpha < 0.025) continue;
      final r = 0.32 + rng.nextDouble() * 0.56;
      dustPaint.color = dustColor.withValues(alpha: alpha);
      canvas.drawCircle(Offset(px, py), r, dustPaint);
    }

    // 顶边沿线散布极细微冰霜点（让整条顶边也有细微寒意）
    for (var i = 0; i < 60; i++) {
      final px = rng.nextDouble() * w;
      final py = rng.nextDouble() * rng.nextDouble() * 14.0;
      final alpha = (1.0 - py / 14.0) * (0.08 + rng.nextDouble() * (dark ? 0.22 : 0.28));
      dustPaint.color = dustColor.withValues(alpha: alpha);
      canvas.drawCircle(Offset(px, py), 0.35 + rng.nextDouble() * 0.45, dustPaint);
    }

    // 4. 顶边极细冰丝边界反光
    canvas.drawLine(
      const Offset(0, 0.5),
      Offset(w, 0.5),
      Paint()
        ..color = dark ? const Color(0x40E2F2FF) : const Color(0x90FFFFFF)
        ..strokeWidth = 0.7,
    );
  }

  @override
  bool shouldRepaint(covariant _WindowpaneFrostPainter oldDelegate) =>
      oldDelegate.dark != dark;
}
