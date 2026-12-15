import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;

/// One exchange's funding data for one coin.
class Quote {
  final String symbol;
  final String base;

  /// Funding rate in percent, charged once per [intervalHours].
  final double ratePct;
  final double intervalHours;
  final DateTime? nextFunding;

  const Quote({
    required this.symbol,
    required this.base,
    required this.ratePct,
    required this.intervalHours,
    this.nextFunding,
  });

  /// Rate converted to an 8-hour equivalent, so different intervals compare fairly.
  double get per8h => ratePct * 8 / intervalHours;
}

/// The same coin on Delta Exchange and Binance.
class Pair {
  final String base;
  final Quote delta;
  final Quote binance;

  const Pair({required this.base, required this.delta, required this.binance});

  /// Delta minus Binance, per 8 hours, in percent.
  double get spread8h => delta.per8h - binance.per8h;
}


/// Delta Exchange India. Public endpoints, no API key needed.
/// Docs: https://docs.delta.exchange
/// For Delta International, change the host to api.delta.exchange.
class DeltaSource {
  static const _host = 'api.india.delta.exchange';

  Future<Map<String, Quote>> fetch() async {
    final hours = await _intervals();

    final res = await http
        .get(Uri.https(_host, '/v2/tickers', {'contract_types': 'perpetual_futures'}))
        .timeout(const Duration(seconds: 15));
    if (res.statusCode != 200) throw Exception('Delta HTTP ${res.statusCode}');

    final body = jsonDecode(res.body) as Map<String, dynamic>;
    final list = (body['result'] as List).cast<Map<String, dynamic>>();

    final out = <String, Quote>{};
    for (final t in list) {
      final symbol = t['symbol']?.toString();
      // VERIFY: Delta's funding_rate appears to be a percentage (e.g. "0.01").
      final rate = double.tryParse('${t['funding_rate']}');
      if (symbol == null || rate == null) continue;
      final base = t['underlying_asset_symbol']?.toString() ?? _baseOf(symbol);
      out.putIfAbsent(
        base,
        () => Quote(
          symbol: symbol,
          base: base,
          ratePct: rate,
          intervalHours: hours[symbol] ?? 8,
        ),
      );
    }
    return out;
  }

  /// Funding interval per contract, from product_specs.rate_exchange_interval (seconds).
  /// Falls back to 8 hours if the call fails.
  Future<Map<String, double>> _intervals() async {
    try {
      final res = await http
          .get(Uri.https(_host, '/v2/products', {
            'contract_types': 'perpetual_futures',
            'page_size': '500',
          }))
          .timeout(const Duration(seconds: 15));
      if (res.statusCode != 200) return {};
      final list = (jsonDecode(res.body)['result'] as List).cast<Map<String, dynamic>>();
      final out = <String, double>{};
      for (final p in list) {
        final specs = p['product_specs'] as Map<String, dynamic>?;
        final sec = specs?['rate_exchange_interval'];
        final symbol = p['symbol']?.toString();
        if (symbol != null && sec is num && sec > 0) out[symbol] = sec / 3600;
      }
      return out;
    } catch (_) {
      return {};
    }
  }

  String _baseOf(String symbol) =>
      symbol.replaceFirst(RegExp(r'(USDT|USD)$'), '');
}


/// Binance USDT-M futures. Public endpoints, no API key needed.
/// Note: fapi.binance.com is blocked in some countries (HTTP 451).
class BinanceSource {
  static const _host = 'fapi.binance.com';

  Future<Map<String, Quote>> fetch() async {
    final hours = await _intervals();

    final res = await http
        .get(Uri.https(_host, '/fapi/v1/premiumIndex'))
        .timeout(const Duration(seconds: 15));
    if (res.statusCode != 200) throw Exception('Binance HTTP ${res.statusCode}');

    final list = (jsonDecode(res.body) as List).cast<Map<String, dynamic>>();
    final out = <String, Quote>{};
    for (final m in list) {
      final symbol = m['symbol']?.toString();
      if (symbol == null || !symbol.endsWith('USDT') || symbol.contains('_')) continue;
      final rate = double.tryParse('${m['lastFundingRate']}');
      if (rate == null) continue;

      // 1000SHIBUSDT -> SHIB, so it matches Delta's SHIB.
      final base = symbol
          .substring(0, symbol.length - 4)
          .replaceFirst(RegExp(r'^(1000000|10000|1000)(?=[A-Z])'), '');

      final nextMs = (m['nextFundingTime'] as num?)?.toInt() ?? 0;
      out[base] = Quote(
        symbol: symbol,
        base: base,
        ratePct: rate * 100, // Binance gives a fraction
        intervalHours: hours[symbol] ?? 8,
        nextFunding:
            nextMs > 0 ? DateTime.fromMillisecondsSinceEpoch(nextMs) : null,
      );
    }
    return out;
  }

  /// Contracts with a non-default interval (e.g. 4h or 1h). Others are 8h.
  Future<Map<String, double>> _intervals() async {
    try {
      final res = await http
          .get(Uri.https(_host, '/fapi/v1/fundingInfo'))
          .timeout(const Duration(seconds: 15));
      if (res.statusCode != 200) return {};
      final list = (jsonDecode(res.body) as List).cast<Map<String, dynamic>>();
      final out = <String, double>{};
      for (final m in list) {
        final h = m['fundingIntervalHours'];
        final s = m['symbol']?.toString();
        if (s != null && h is num && h > 0) out[s] = h.toDouble();
      }
      return out;
    } catch (_) {
      return {};
    }
  }
}


void main() => runApp(const FundingApp());

class FundingApp extends StatelessWidget {
  const FundingApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Funding spread',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        useMaterial3: true,
        brightness: Brightness.dark,
        colorSchemeSeed: const Color(0xFF2A9D8F),
      ),
      home: const HomePage(),
    );
  }
}

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  final _delta = DeltaSource();
  final _binance = BinanceSource();

  List<Pair> _pairs = [];
  String? _deltaError;
  String? _binanceError;
  bool _loading = false;
  bool _highToLow = true;
  bool _absolute = true;
  String _query = '';
  Timer? _timer;
  DateTime? _updated;

  @override
  void initState() {
    super.initState();
    _load();
    _timer = Timer.periodic(const Duration(seconds: 60), (_) => _load());
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() => _loading = true);
    Map<String, Quote> d = {}, b = {};
    String? dErr, bErr;
    await Future.wait([
      _delta.fetch().then((v) => d = v).catchError((e) {
        dErr = e.toString().replaceFirst('Exception: ', '');
        return d;
      }),
      _binance.fetch().then((v) => b = v).catchError((e) {
        bErr = e.toString().replaceFirst('Exception: ', '');
        return b;
      }),
    ]);
    final pairs = <Pair>[];
    for (final e in d.entries) {
      final other = b[e.key];
      if (other != null) pairs.add(Pair(base: e.key, delta: e.value, binance: other));
    }
    if (!mounted) return;
    setState(() {
      _pairs = pairs;
      _deltaError = dErr;
      _binanceError = bErr;
      _updated = DateTime.now();
      _loading = false;
    });
  }

  List<Pair> get _visible {
    final q = _query.trim().toUpperCase();
    final list = _pairs.where((p) => q.isEmpty || p.base.contains(q)).toList();
    double key(Pair p) => _absolute ? p.spread8h.abs() : p.spread8h;
    list.sort((a, b) => _highToLow ? key(b).compareTo(key(a)) : key(a).compareTo(key(b)));
    return list;
  }

  @override
  Widget build(BuildContext context) {
    final items = _visible;
    final errors = [
      if (_deltaError != null) 'Delta: $_deltaError',
      if (_binanceError != null) 'Binance: $_binanceError',
    ];

    return Scaffold(
      appBar: AppBar(
        title: const Text('Delta vs Binance'),
        actions: [
          IconButton(
            tooltip: _highToLow ? 'High to low' : 'Low to high',
            icon: Icon(_highToLow ? Icons.arrow_downward : Icons.arrow_upward),
            onPressed: () => setState(() => _highToLow = !_highToLow),
          ),
          IconButton(
            tooltip: 'Refresh',
            icon: const Icon(Icons.refresh),
            onPressed: _loading ? null : _load,
          ),
        ],
        bottom: _loading
            ? const PreferredSize(
                preferredSize: Size.fromHeight(2),
                child: LinearProgressIndicator(minHeight: 2),
              )
            : null,
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
            child: TextField(
              decoration: const InputDecoration(
                hintText: 'Search a coin, e.g. BTC',
                prefixIcon: Icon(Icons.search),
                border: OutlineInputBorder(),
                isDense: true,
              ),
              onChanged: (v) => setState(() => _query = v),
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Row(
              children: [
                FilterChip(
                  label: const Text('Ignore sign'),
                  selected: _absolute,
                  onSelected: (v) => setState(() => _absolute = v),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'Spread = Delta − Binance, per 8 hours',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
              ],
            ),
          ),
          if (errors.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  errors.join('\n'),
                  style: TextStyle(fontSize: 12, color: Theme.of(context).colorScheme.error),
                ),
              ),
            ),
          Expanded(
            child: RefreshIndicator(
              onRefresh: _load,
              child: items.isEmpty
                  ? ListView(children: [
                      Padding(
                        padding: const EdgeInsets.all(32),
                        child: Center(
                          child: Text(_loading
                              ? 'Loading rates…'
                              : 'No matching coins. Pull down to refresh.'),
                        ),
                      ),
                    ])
                  : ListView.separated(
                      itemCount: items.length,
                      separatorBuilder: (_, __) => const Divider(height: 1),
                      itemBuilder: (_, i) => _row(items[i]),
                    ),
            ),
          ),
          if (_updated != null)
            Padding(
              padding: const EdgeInsets.all(6),
              child: Text(
                'Updated ${_hm(_updated!)} · ${items.length} coins on both exchanges',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
        ],
      ),
    );
  }

  Widget _row(Pair p) {
    final s = p.spread8h;
    final color = s >= 0 ? const Color(0xFF4CC38A) : const Color(0xFFFF6B6B);
    final next = p.binance.nextFunding;
    return ListTile(
      title: Text(p.base, style: const TextStyle(fontWeight: FontWeight.w600)),
      subtitle: Text(
        'Delta ${_pct(p.delta.ratePct)} / ${_h(p.delta.intervalHours)}\n'
        'Binance ${_pct(p.binance.ratePct)} / ${_h(p.binance.intervalHours)}'
        '${next != null ? ' · next in ${_eta(next)}' : ''}',
      ),
      isThreeLine: true,
      trailing: Text(
        '${s >= 0 ? '+' : ''}${s.toStringAsFixed(4)}%',
        style: TextStyle(color: color, fontSize: 16, fontWeight: FontWeight.w600),
      ),
    );
  }

  String _pct(double v) => '${v >= 0 ? '+' : ''}${v.toStringAsFixed(4)}%';
  String _h(double h) => '${h == h.roundToDouble() ? h.toInt() : h}h';
  String _hm(DateTime t) =>
      '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';

  String _eta(DateTime t) {
    final d = t.difference(DateTime.now());
    if (d.isNegative) return 'now';
    return '${d.inHours}h ${d.inMinutes % 60}m';
  }
}
