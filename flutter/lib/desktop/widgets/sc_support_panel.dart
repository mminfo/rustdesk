// Painel "Suporte SC": lista os técnicos do broker e, ao clicar em um,
// envia o ID e a senha temporária deste computador para o técnico.
// Só aparece quando o app foi compilado com SC_BROKER_URL (ver src/sc.rs).

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/utils/http_service.dart' as http;

bool isScMode() => scBrokerUrl().isNotEmpty;

String scBrokerUrl() {
  final url = bind.mainGetHardOption(key: 'sc-broker-url');
  return url.endsWith('/') ? url.substring(0, url.length - 1) : url;
}

class ScTech {
  final String id;
  final String name;
  final bool online;
  ScTech(this.id, this.name, this.online);
  factory ScTech.fromJson(Map<String, dynamic> j) =>
      ScTech(j['id'] ?? '', j['name'] ?? '', j['online'] == true);
}

/// Prazo para o técnico conectar depois de aceitar; passado ele, a senha que
/// recebeu deixa de valer.
const _connectDeadline = Duration(minutes: 2);

enum _Phase { list, waiting, accepted, failed }

class ScSupportPanel extends StatefulWidget {
  /// Chamado quando o conteúdo muda de tamanho (a janela se ajusta).
  final VoidCallback? onLayoutChanged;
  const ScSupportPanel({Key? key, this.onLayoutChanged}) : super(key: key);

  @override
  State<ScSupportPanel> createState() => _ScSupportPanelState();
}

class _ScSupportPanelState extends State<ScSupportPanel> {
  final _msg = TextEditingController();
  List<ScTech> _techs = [];
  bool _loading = true;
  String _error = '';
  _Phase _phase = _Phase.list;
  String _info = '';
  String? _requestId;
  // Muda a cada chamada ou cancelamento: respostas de chamadas antigas são
  // descartadas.
  int _callSeq = 0;
  // Senha enviada na última chamada: não pode ser usada de novo.
  String _sentPassword = '';
  bool _sentPasswordRetired = true;
  Timer? _refresh;
  Timer? _poll;
  Timer? _deadline;

  String get _base => scBrokerUrl();
  Map<String, String> get _headers => {
        'Content-Type': 'application/json',
        'X-Client-Key': bind.mainGetHardOption(key: 'sc-client-key'),
      };

  @override
  void initState() {
    super.initState();
    _loadTechs();
    _refresh = Timer.periodic(const Duration(seconds: 15), (_) {
      if (_phase == _Phase.list) _loadTechs();
    });
  }

  @override
  void dispose() {
    _refresh?.cancel();
    _poll?.cancel();
    _deadline?.cancel();
    _retirePassword();
    // Fechou o app com chamado pendente: cancela no broker.
    final rid = _requestId;
    if (_phase == _Phase.waiting && rid != null) _cancelOnBroker(rid);
    _msg.dispose();
    super.dispose();
  }

  void _set(VoidCallback fn) {
    if (!mounted) return;
    setState(fn);
    WidgetsBinding.instance
        .addPostFrameCallback((_) => widget.onLayoutChanged?.call());
  }

  String _errorOf(dynamic resp) {
    try {
      final j = jsonDecode(resp.body);
      if (j is Map && j['error'] != null) return j['error'].toString();
    } catch (_) {}
    return 'Erro ${resp.statusCode}';
  }

  Future<void> _loadTechs() async {
    try {
      final resp =
          await http.get(Uri.parse('$_base/api/techs'), headers: _headers);
      if (resp.statusCode != 200) {
        _set(() {
          _loading = false;
          _error = _errorOf(resp);
        });
        return;
      }
      final list = (jsonDecode(resp.body) as List)
          .map((e) => ScTech.fromJson(e as Map<String, dynamic>))
          .toList();
      _set(() {
        _loading = false;
        _error = '';
        _techs = list;
      });
    } catch (e) {
      _set(() {
        _loading = false;
        _error = 'Sem contato com o servidor de suporte';
      });
    }
  }

  Future<void> _cancelOnBroker(String requestId) async {
    try {
      await http.post(Uri.parse('$_base/api/requests/$requestId/cancel'),
          headers: _headers);
    } catch (_) {
      // Sem contato: o chamado expira sozinho no broker.
    }
  }

  /// Troca a senha já enviada: o técnico pode tê-la recebido no mesmo instante
  /// em que o chamado terminou sem atendimento.
  Future<void> _retirePassword() async {
    if (_sentPasswordRetired) return;
    _sentPasswordRetired = true;
    await bind.mainUpdateTemporaryPassword();
  }

  /// Senha ainda não enviada a ninguém, ou vazio se ela não ficar pronta.
  Future<String> _freshPassword() async {
    // A troca leva cerca de um segundo para aparecer aqui.
    for (var i = 0; i < 25; i++) {
      final pw = await bind.mainGetTemporaryPassword();
      if (pw.isNotEmpty && pw != '-' && pw != _sentPassword) return pw;
      if (pw == _sentPassword) await _retirePassword();
      await Future.delayed(const Duration(milliseconds: 200));
    }
    return '';
  }

  Future<void> _call(ScTech tech) async {
    final call = ++_callSeq;
    _deadline?.cancel();
    bool isStale() => !mounted || call != _callSeq;
    _set(() {
      _phase = _Phase.waiting;
      _info = 'Chamando ${tech.name}...';
    });
    final id = (await bind.mainGetMyId()).replaceAll(' ', '');
    final pw = await _freshPassword();
    if (isStale()) return;
    if (id.isEmpty || pw.isEmpty) {
      _set(() {
        _phase = _Phase.failed;
        _info = 'Ainda conectando ao servidor. Aguarde alguns segundos e tente de novo.';
      });
      return;
    }
    _sentPassword = pw;
    _sentPasswordRetired = false;
    try {
      final resp = await http.post(Uri.parse('$_base/api/requests'),
          headers: _headers,
          body: jsonEncode({
            'tech_id': tech.id,
            'rustdesk_id': id,
            'password': pw,
            'hostname': Platform.localHostname,
            'username': Platform.environment['USERNAME'] ??
                Platform.environment['USER'] ??
                '',
            'os': '${Platform.operatingSystem} ${Platform.operatingSystemVersion}',
            'message': _msg.text.trim(),
          }));
      if (resp.statusCode != 201) {
        if (isStale()) return;
        _retirePassword();
        _set(() {
          _phase = _Phase.failed;
          _info = _errorOf(resp);
        });
        return;
      }
      final String requestId = jsonDecode(resp.body)['request_id'];
      if (isStale()) {
        // Cancelou ou fechou enquanto o pedido era enviado.
        await _cancelOnBroker(requestId);
        return;
      }
      _requestId = requestId;
      _set(() => _info = 'Aguardando ${tech.name} atender...');
      _poll?.cancel();
      _poll = Timer.periodic(const Duration(seconds: 2), (_) => _checkStatus());
    } catch (e) {
      if (isStale()) return;
      _retirePassword();
      _set(() {
        _phase = _Phase.failed;
        _info = 'Sem contato com o servidor de suporte';
      });
    }
  }

  Future<void> _checkStatus() async {
    final rid = _requestId;
    if (rid == null) return;
    try {
      final resp = await http.get(Uri.parse('$_base/api/requests/$rid'),
          headers: _headers);
      if (rid != _requestId || _phase != _Phase.waiting) return;
      if (resp.statusCode == 404) {
        // O broker reiniciou e não conhece mais o chamado.
        _poll?.cancel();
        _retirePassword();
        _set(() {
          _phase = _Phase.failed;
          _info = 'O chamado foi perdido. Tente de novo.';
        });
        return;
      }
      if (resp.statusCode != 200) return;
      final j = jsonDecode(resp.body);
      final tech = (j['tech_name'] ?? '').toString();
      switch (j['status']) {
        case 'pending':
          return;
        case 'accepted':
          _poll?.cancel();
          // Não afeta uma sessão já aberta.
          _deadline = Timer(_connectDeadline, _retirePassword);
          _set(() {
            _phase = _Phase.accepted;
            _info = '${tech.isEmpty ? "O técnico" : tech} está conectando...';
          });
          break;
        case 'declined':
          _poll?.cancel();
          _retirePassword();
          _set(() {
            _phase = _Phase.failed;
            _info = 'O técnico não pode atender agora. Tente outro técnico.';
          });
          break;
        default:
          _poll?.cancel();
          _retirePassword();
          _set(() {
            _phase = _Phase.failed;
            _info = 'O chamado não foi atendido a tempo. Tente de novo.';
          });
      }
    } catch (_) {}
  }

  Future<void> _cancel() async {
    _poll?.cancel();
    _callSeq++;
    _retirePassword();
    final rid = _requestId;
    _requestId = null;
    _set(() => _phase = _Phase.list);
    if (rid != null) await _cancelOnBroker(rid);
    _loadTechs();
  }

  void _back() {
    _deadline?.cancel();
    _retirePassword();
    _requestId = null;
    _set(() => _phase = _Phase.list);
    _loadTechs();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    Widget body;
    switch (_phase) {
      case _Phase.waiting:
        body = Column(children: [
          const SizedBox(
              width: 28, height: 28, child: CircularProgressIndicator()),
          const SizedBox(height: 12),
          Text(_info, textAlign: TextAlign.center),
          const SizedBox(height: 12),
          OutlinedButton(onPressed: _cancel, child: const Text('Cancelar')),
        ]);
        break;
      case _Phase.accepted:
        body = Column(children: [
          const Icon(Icons.check_circle, color: Colors.green, size: 32),
          const SizedBox(height: 8),
          Text(_info, textAlign: TextAlign.center),
          const SizedBox(height: 4),
          Text('Mantenha esta janela aberta durante o atendimento.',
              textAlign: TextAlign.center, style: theme.textTheme.bodySmall),
          const SizedBox(height: 8),
          TextButton(onPressed: _back, child: const Text('Voltar')),
        ]);
        break;
      case _Phase.failed:
        body = Column(children: [
          const Icon(Icons.info_outline, color: Colors.orange, size: 32),
          const SizedBox(height: 8),
          Text(_info, textAlign: TextAlign.center),
          const SizedBox(height: 8),
          TextButton(onPressed: _back, child: const Text('Voltar')),
        ]);
        break;
      case _Phase.list:
        body = _buildList(theme);
    }
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 8, 16, 8),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: theme.dividerColor),
      ),
      child: SizedBox(width: double.infinity, child: body),
    );
  }

  Widget _buildList(ThemeData theme) {
    if (_loading) {
      return const Center(
          child: SizedBox(
              width: 24, height: 24, child: CircularProgressIndicator()));
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text('Chamar o suporte',
            style: theme.textTheme.titleMedium
                ?.copyWith(fontWeight: FontWeight.bold)),
        const SizedBox(height: 8),
        TextField(
          controller: _msg,
          maxLength: 300,
          maxLines: 2,
          minLines: 1,
          decoration: const InputDecoration(
            isDense: true,
            hintText: 'Descreva o problema (opcional)',
            counterText: '',
          ),
        ),
        const SizedBox(height: 8),
        if (_error.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: Text(_error, style: const TextStyle(color: Colors.red)),
          ),
        if (_error.isEmpty && _techs.isEmpty)
          const Text('Nenhum técnico cadastrado.'),
        ..._techs.map((t) => Padding(
              padding: const EdgeInsets.symmetric(vertical: 3),
              child: ElevatedButton(
                onPressed: t.online ? () => _call(t) : null,
                style: ElevatedButton.styleFrom(
                  alignment: Alignment.centerLeft,
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                ),
                child: Row(children: [
                  Icon(Icons.circle,
                      size: 10,
                      color: t.online ? Colors.greenAccent : Colors.grey),
                  const SizedBox(width: 8),
                  Expanded(
                      child: Text(t.name,
                          maxLines: 2, overflow: TextOverflow.ellipsis)),
                  if (!t.online)
                    const Text('offline', style: TextStyle(fontSize: 11)),
                ]),
              ),
            )),
        if (_error.isNotEmpty)
          TextButton(
              onPressed: () {
                _set(() => _loading = true);
                _loadTechs();
              },
              child: const Text('Tentar de novo')),
      ],
    );
  }
}
