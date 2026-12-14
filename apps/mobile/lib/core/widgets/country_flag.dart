import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../theme/color_tokens.dart';

/// A country's flag, drawn: emoji flags are letters on Windows and missing
/// from many Linux fonts. Simplified to what reads at row size (emblems
/// left out, stars as dots). A country it has no drawing for, or none at
/// all, shows a globe.
///
/// The colours are the flags' own, not the theme's: a flag is data.
class CountryFlag extends StatelessWidget {
  const CountryFlag({required this.iso, super.key, this.width = 28});

  final String? iso;
  final double width;

  static bool canDraw(String? iso) => iso != null && _flags.containsKey(iso);

  @override
  Widget build(BuildContext context) {
    final NebulaPalette p = context.palette;
    final double height = width * 2 / 3;
    final _Flag? flag = iso == null ? null : _flags[iso];
    if (flag == null) {
      return SizedBox(
        width: width,
        height: height,
        child: Icon(Icons.public, size: height, color: p.textMuted),
      );
    }
    return ExcludeSemantics(
      child: Container(
        width: width,
        height: height,
        foregroundDecoration: BoxDecoration(
          borderRadius: BorderRadius.circular(3),
          border: Border.all(
            color: p.textPrimary.withValues(alpha: 0.18),
            width: 0.5,
          ),
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(3),
          child: CustomPaint(painter: _FlagPainter(flag)),
        ),
      ),
    );
  }
}

typedef _Flag = void Function(Canvas canvas, Size size);

class _FlagPainter extends CustomPainter {
  _FlagPainter(this.flag);

  final _Flag flag;

  @override
  void paint(Canvas canvas, Size size) => flag(canvas, size);

  @override
  bool shouldRepaint(_FlagPainter old) => old.flag != flag;
}

Paint _paint(int argb) => Paint()..color = Color(argb);

/// Stripes across, top to bottom, in proportion to [weights].
_Flag _across(List<int> colours, [List<double>? weights]) =>
    (Canvas c, Size s) {
      final List<double> w = weights ?? List<double>.filled(colours.length, 1);
      final double total = w.reduce((double a, double b) => a + b);
      double y = 0;
      for (int i = 0; i < colours.length; i++) {
        final double h = s.height * w[i] / total;
        c.drawRect(Rect.fromLTWH(0, y, s.width, h + 0.5), _paint(colours[i]));
        y += h;
      }
    };

/// Stripes down, left to right.
_Flag _down(List<int> colours, [List<double>? weights]) => (Canvas c, Size s) {
  final List<double> w = weights ?? List<double>.filled(colours.length, 1);
  final double total = w.reduce((double a, double b) => a + b);
  double x = 0;
  for (int i = 0; i < colours.length; i++) {
    final double wd = s.width * w[i] / total;
    c.drawRect(Rect.fromLTWH(x, 0, wd + 0.5, s.height), _paint(colours[i]));
    x += wd;
  }
};

/// A Nordic cross: [cross] on [ground], with an optional [inner] cross.
_Flag _nordic(int ground, int cross, [int? inner]) => (Canvas c, Size s) {
  c.drawRect(Offset.zero & s, _paint(ground));
  final double x = s.width * 0.36;
  final double t = s.height * (inner == null ? 0.2 : 0.26);
  c
    ..drawRect(Rect.fromLTWH(x - t / 2, 0, t, s.height), _paint(cross))
    ..drawRect(
      Rect.fromLTWH(0, s.height / 2 - t / 2, s.width, t),
      _paint(cross),
    );
  if (inner != null) {
    final double u = t * 0.5;
    c
      ..drawRect(Rect.fromLTWH(x - u / 2, 0, u, s.height), _paint(inner))
      ..drawRect(
        Rect.fromLTWH(0, s.height / 2 - u / 2, s.width, u),
        _paint(inner),
      );
  }
};

/// [base], then [extra] drawn over it.
_Flag _with(_Flag base, _Flag extra) => (Canvas c, Size s) {
  base(c, s);
  extra(c, s);
};

_Flag _disc(int colour, {double r = 0.3, double dx = 0.5}) =>
    (Canvas c, Size s) => c.drawCircle(
      Offset(s.width * dx, s.height / 2),
      s.height * r,
      _paint(colour),
    );

const int _red = 0xFFDA291C;
const int _white = 0xFFFFFFFF;
const int _blue = 0xFF0039A6;
const int _navy = 0xFF012169;
const int _green = 0xFF239F40;
const int _yellow = 0xFFFFCD00;
const int _black = 0xFF000000;

void _unionJack(Canvas c, Size s) {
  c.drawRect(Offset.zero & s, _paint(_navy));
  final Paint white = _paint(_white)
    ..strokeWidth = s.height * 0.2
    ..style = PaintingStyle.stroke;
  final Paint red = _paint(0xFFC8102E)
    ..strokeWidth = s.height * 0.07
    ..style = PaintingStyle.stroke;
  for (final Paint p in <Paint>[white, red]) {
    c
      ..drawLine(Offset.zero, Offset(s.width, s.height), p)
      ..drawLine(Offset(0, s.height), Offset(s.width, 0), p);
  }
  c
    ..drawRect(
      Rect.fromCenter(
        center: s.center(Offset.zero),
        width: s.width,
        height: s.height * 0.33,
      ),
      _paint(_white),
    )
    ..drawRect(
      Rect.fromCenter(
        center: s.center(Offset.zero),
        width: s.height * 0.33,
        height: s.height,
      ),
      _paint(_white),
    )
    ..drawRect(
      Rect.fromCenter(
        center: s.center(Offset.zero),
        width: s.width,
        height: s.height * 0.2,
      ),
      _paint(0xFFC8102E),
    )
    ..drawRect(
      Rect.fromCenter(
        center: s.center(Offset.zero),
        width: s.height * 0.2,
        height: s.height,
      ),
      _paint(0xFFC8102E),
    );
}

final Map<String, _Flag> _flags = <String, _Flag>{
  'AE': _with(
    _across(<int>[0xFF00732F, _white, _black]),
    (Canvas c, Size s) => c.drawRect(
      Rect.fromLTWH(0, 0, s.width * 0.25, s.height),
      _paint(0xFFFF0000),
    ),
  ),
  'AM': _across(<int>[0xFFD90012, 0xFF0033A0, 0xFFF2A800]),
  'AT': _across(<int>[0xFFC8102E, _white, 0xFFC8102E]),
  'AU': (Canvas c, Size s) {
    c.drawRect(Offset.zero & s, _paint(_navy));
    c.save();
    c.clipRect(Rect.fromLTWH(0, 0, s.width / 2, s.height / 2));
    c.scale(0.5);
    _unionJack(c, s);
    c.restore();
    for (final Offset o in <Offset>[
      Offset(s.width * 0.25, s.height * 0.75),
      Offset(s.width * 0.75, s.height * 0.3),
      Offset(s.width * 0.82, s.height * 0.7),
    ]) {
      c.drawCircle(o, s.height * 0.06, _paint(_white));
    }
  },
  'BE': _down(<int>[_black, 0xFFFDDA24, 0xFFEF3340]),
  'BG': _across(<int>[_white, 0xFF00966E, 0xFFD62612]),
  'BR': (Canvas c, Size s) {
    c.drawRect(Offset.zero & s, _paint(0xFF009739));
    c.drawPath(
      Path()
        ..moveTo(s.width * 0.08, s.height / 2)
        ..lineTo(s.width / 2, s.height * 0.1)
        ..lineTo(s.width * 0.92, s.height / 2)
        ..lineTo(s.width / 2, s.height * 0.9)
        ..close(),
      _paint(0xFFFEDD00),
    );
    c.drawCircle(s.center(Offset.zero), s.height * 0.22, _paint(0xFF012169));
  },
  'CA': _with(
    _down(<int>[0xFFD52B1E, _white, 0xFFD52B1E], <double>[1, 2, 1]),
    (Canvas c, Size s) => c.drawPath(
      Path()
        ..moveTo(s.width / 2, s.height * 0.2)
        ..lineTo(s.width * 0.62, s.height * 0.55)
        ..lineTo(s.width / 2, s.height * 0.8)
        ..lineTo(s.width * 0.38, s.height * 0.55)
        ..close(),
      _paint(0xFFD52B1E),
    ),
  ),
  'CH': (Canvas c, Size s) {
    c.drawRect(Offset.zero & s, _paint(_red));
    final Offset m = s.center(Offset.zero);
    final double a = s.height * 0.56;
    final double t = s.height * 0.18;
    c
      ..drawRect(
        Rect.fromCenter(center: m, width: a, height: t),
        _paint(_white),
      )
      ..drawRect(
        Rect.fromCenter(center: m, width: t, height: a),
        _paint(_white),
      );
  },
  'CZ': _with(
    _across(<int>[_white, 0xFFD7141A]),
    (Canvas c, Size s) => c.drawPath(
      Path()
        ..moveTo(0, 0)
        ..lineTo(s.width / 2, s.height / 2)
        ..lineTo(0, s.height)
        ..close(),
      _paint(0xFF11457E),
    ),
  ),
  'DE': _across(<int>[_black, 0xFFDD0000, 0xFFFFCE00]),
  'DK': _nordic(0xFFC8102E, _white),
  'EE': _across(<int>[0xFF0072CE, _black, _white]),
  'ES': _across(<int>[0xFFAA151B, 0xFFF1BF00, 0xFFAA151B], <double>[1, 2, 1]),
  'FI': _nordic(_white, 0xFF002F6C),
  'FR': _down(<int>[0xFF002654, _white, 0xFFED2939]),
  'GB': _unionJack,
  'GE': (Canvas c, Size s) {
    c.drawRect(Offset.zero & s, _paint(_white));
    final Offset m = s.center(Offset.zero);
    final double t = s.height * 0.2;
    c
      ..drawRect(
        Rect.fromCenter(center: m, width: s.width, height: t),
        _paint(0xFFFF0000),
      )
      ..drawRect(
        Rect.fromCenter(center: m, width: t, height: s.height),
        _paint(0xFFFF0000),
      );
  },
  'HK': _with(_across(<int>[0xFFDE2910]), _disc(_white, r: 0.22)),
  'HU': _across(<int>[0xFFCE2939, _white, 0xFF477050]),
  'IE': _down(<int>[0xFF169B62, _white, 0xFFFF883E]),
  'IN': _with(
    _across(<int>[0xFFFF9933, _white, 0xFF138808]),
    (Canvas c, Size s) => c.drawCircle(
      s.center(Offset.zero),
      s.height * 0.12,
      _paint(0xFF000080)
        ..style = PaintingStyle.stroke
        ..strokeWidth = s.height * 0.035,
    ),
  ),
  'IR': _with(_across(<int>[_green, _white, _red]), _disc(_red, r: 0.1)),
  'IT': _down(<int>[0xFF009246, _white, 0xFFCE2B37]),
  'JP': _with(_across(<int>[_white]), _disc(0xFFBC002D, r: 0.3)),
  'KR': (Canvas c, Size s) {
    c.drawRect(Offset.zero & s, _paint(_white));
    final Rect r = Rect.fromCircle(
      center: s.center(Offset.zero),
      radius: s.height * 0.25,
    );
    c
      ..drawArc(r, math.pi, math.pi, true, _paint(0xFFCD2E3A))
      ..drawArc(r, 0, math.pi, true, _paint(0xFF0047A0));
  },
  'LT': _across(<int>[0xFFFDB913, 0xFF006A44, 0xFFC1272D]),
  'LV': _across(<int>[0xFF9E3039, _white, 0xFF9E3039], <double>[2, 1, 2]),
  'NL': _across(<int>[0xFFAE1C28, _white, 0xFF21468B]),
  'NO': _nordic(0xFFBA0C2F, _white, 0xFF00205B),
  'PL': _across(<int>[_white, 0xFFDC143C]),
  'PT': _with(
    _down(<int>[0xFF006600, 0xFFFF0000], <double>[2, 3]),
    _disc(0xFFFFE900, r: 0.2, dx: 0.4),
  ),
  'RO': _down(<int>[0xFF002B7F, 0xFFFCD116, 0xFFCE1126]),
  'RS': _across(<int>[0xFFC6363C, 0xFF0C4076, _white]),
  'RU': _across(<int>[_white, _blue, 0xFFD52B1E]),
  'SE': _nordic(0xFF006AA7, 0xFFFECC00),
  'SG': _across(<int>[0xFFEF3340, _white]),
  'TR': (Canvas c, Size s) {
    c.drawRect(Offset.zero & s, _paint(0xFFE30A17));
    final Offset m = Offset(s.width * 0.4, s.height / 2);
    c
      ..drawCircle(m, s.height * 0.25, _paint(_white))
      ..drawCircle(
        m + Offset(s.height * 0.07, 0),
        s.height * 0.2,
        _paint(0xFFE30A17),
      )
      ..drawCircle(
        Offset(s.width * 0.6, s.height / 2),
        s.height * 0.08,
        _paint(_white),
      );
  },
  'UA': _across(<int>[0xFF0057B7, _yellow]),
  'US': (Canvas c, Size s) {
    for (int i = 0; i < 13; i++) {
      c.drawRect(
        Rect.fromLTWH(0, s.height * i / 13, s.width, s.height / 13 + 0.5),
        _paint(i.isEven ? 0xFFB22234 : _white),
      );
    }
    c.drawRect(
      Rect.fromLTWH(0, 0, s.width * 0.4, s.height * 7 / 13),
      _paint(0xFF3C3B6E),
    );
  },
};

/// A place's flags: the country traffic leaves from, and for a relay the
/// country it enters through, smaller at the corner. Exit first, as the
/// place is named.
class PlaceFlags extends StatelessWidget {
  const PlaceFlags({required this.exit, super.key, this.via, this.width = 28});

  final String? exit;
  final String? via;
  final double width;

  @override
  Widget build(BuildContext context) {
    if (via == null || via == exit) {
      return CountryFlag(iso: exit, width: width);
    }
    final double small = width * 0.6;
    return SizedBox(
      width: width + small * 0.4,
      height: width * 2 / 3 + small * 2 / 3 * 0.45,
      child: Stack(
        children: <Widget>[
          CountryFlag(iso: exit, width: width),
          PositionedDirectional(
            end: 0,
            bottom: 0,
            child: DecoratedBox(
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(3),
                border: Border.all(color: context.palette.canvas, width: 1.5),
              ),
              child: CountryFlag(iso: via, width: small),
            ),
          ),
        ],
      ),
    );
  }
}
